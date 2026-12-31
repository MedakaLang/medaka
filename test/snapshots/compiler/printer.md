# META
source_lines=3382
stages=DESUGAR,MARK
# SOURCE
-- Pretty printer for Medaka, producing parseable source from the AST
-- (compiler/frontend/ast.mdk): consistent precedence/parenthesization,
-- operator and keyword spelling, and a Wadler/Leijen document layout engine.
--
-- This is the foundation under the formatter (`medaka fmt`), REPL echo,
-- `medaka new` scaffolding, `lint --fix`, and LSP hover.  The comment-free
-- entry points (`programToString` / `exprToString` / `declToString`) never see
-- a comment; `medaka fmt` (tools/fmt.mdk) hands this module each declaration's
-- interior comments through `setComments` and the printer attaches every one to
-- the layout unit it documents (see "Comments" below).
--
-- ONE layout policy, applied wherever an expression can appear:
--   1. a construct stays on one line when it fits the width;
--   2. a `binder = body` / `pat => body` / `let x = body` / `r := body` that
--      does not fit breaks AFTER the separator and hangs the body one indent
--      step below it — except a bracketed body (list/tuple/record) or an
--      application whose last argument is self-indenting (a lambda, a block,
--      a literal), which keeps its opener on the separator line and breaks
--      INSIDE (the shape every mainstream formatter uses for these);
--   3. a body that still does not fit breaks its OUTERMOST group: an operator
--      chain puts one operand per line with the operator LEADING; an
--      application puts one argument per line; a collection explodes; an
--      `if` ladders `then`/`else`; a signature puts one arrow per line;
--   4. inner groups stay flat while they fit, so the reader sees the largest
--      structure first.
-- Indentation is 2 spaces per step, always a multiple of 2; no alignment.
--
-- AST notes:
--   * `ELoc` wrappers are transparent; the printer peels them for layout
--     decisions and reads them for source lines (comment placement, blank
--     lines).
--   * EMethodRef/EDictApp carry only a name; both print transparently as that
--     name.  EVarAt/EMethodAt/EDictAt/EAnnot-internal nodes are typed-pipeline
--     only and never reach the printer from the parser; transparent fallbacks
--     keep the match total.

import frontend.ast.{
  guardMissName,
  stripLocE,
  isPathThrough,
  firstTyLoc,
  EffAtomTy(..),
  qualifierSource,
  effAtomSurface,
  binderDomainSurface,
  ctorBindersSurface,
  DeriveRef(..),
  deriveRefName,
  dDataUnresolved,
  KindAnn(..),
  tyParamSources,
  Loc(..),
  Lit(..),
  Ty(..),
  Constraint(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  InterpPart(..),
  GuardArm(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  Expr(..),
  UseMember(..),
  useMemberLoc,
  UsePath(..),
  PropParam(..),
  MethodDefault(..),
  IfaceMethod(..),
  Super(..),
  Require(..),
  ImplMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
  ExternDecl(..),
  ExternBind(..),
  Attr(..),
  authTermsSurface,
}
import frontend.ast_walk.{childExprs}
import support.util.{
  u64HalvesHex, i64HalvesLiteral, zipL, joinWith, listLen, allList, isEmptyL,
  isNonEmptyL, escOneHex2, dedup, initList, lookupAssoc, reverseL
}
import array.{partitionPoint}
import list.{last, sortBy, zipWith}
import hex as Hex
import bytes as B
import support.char.{hiddenAlone, hiddenInSource, isUpper, isIdentChar}
import frontend.lex_literal.{readCharacter, readByteLiteral}
import string as S

-- ── Document algebra ──────────────────────────────

public export data Doc =
  | Nil
  | Text String
  | Cat Doc Doc
  -- flat: " "   broken: newline + indent
  | Line
  -- flat: ""    broken: newline + indent
  | Softline
  -- always newline + indent
  | Hardline
  -- an EMPTY output line (no indent) — a preserved blank line between two
  -- statements/arms.  Forces the enclosing group broken.
  | BlankLine
  | Nest Int Doc
  | Group Doc
  -- FlatAlt a b: render `a` when the enclosing group is BROKEN, `b` when FLAT.
  -- A break-only trailing comma is `FlatAlt (text ",") Nil`.
  | FlatAlt Doc Doc
  -- Alt a b: render `a` when its FIRST LINE fits from the current column,
  -- otherwise `b`.  Both share their sub-documents; only one is rendered.
  -- This is how an application chooses between hugging its last argument
  -- (`f x (y =>⏎  …)`) and putting every argument on its own line.
  | Alt Doc Doc
  -- AltBelow w a b: render `a` when its first line fits from the current
  -- column, otherwise `b`, as `Alt` does.  It differs in what an enclosing
  -- choice measures: `a` while a line of `w` columns fits one indent step below
  -- the current indentation, and `b` once it does not.  So a separator moves the
  -- text below while `a` can be whole there, and keeps it on its own line, as
  -- `b`, when moving would not help.
  | AltBelow Int Doc Doc
  -- Whole d: `d` on one line, broken group around it or not.  A `d` with a forced
  -- newline never fits, so an `Alt` that needs it whole takes its other form.
  | Whole Doc
  -- Hang sep body: `sep body` on one line when that fits; else `sep` then the
  -- body one indent step below when the body then fits on ONE line; else
  -- `sep body` inline with the body breaking its own interior (so a list or
  -- record keeps its opener on the separator line).
  | Hang String Doc
  -- LineComment text: a trailing `--` comment anchored to the unit it
  -- documents.  Renders inline as `"  " ++ text`.  It ends the output line, so
  -- every enclosing group is forced broken, and a group that PRECEDES it on
  -- the line is measured only up to it.
  | LineComment String
  -- Fill sepFirst items: FILL (wrap-at-width) layout for a sequence.  When the
  -- enclosing group is FLAT it is exactly `sepBy Line items`.  When BROKEN it
  -- packs greedily: each item goes on the current line if it still fits
  -- `defaultWidth`, otherwise it starts a new line at the current indent.
  -- The leading Bool says whether a separator precedes the FIRST item of this
  -- (sub)sequence — the render loop re-pushes the unconsumed tail as
  -- `Fill True rest`.  Items must be BREAK-FREE: they render Flat.
  | Fill Bool (List Doc)

text : String -> Doc
text s = Text s

group : Doc -> Doc
group d = Group d

-- the break-only trailing comma for a delimited list: `,` when broken, nothing
-- when flat.
trailingCommaDoc : Doc
trailingCommaDoc = FlatAlt (text ",") Nil

-- one 2-space indent step
nest : Doc -> Doc
nest d = Nest 2 d

sepBy : Doc -> List Doc -> Doc
sepBy _ [] = Nil
sepBy _ [x] = x
sepBy sep (x :: xs) = Cat x (Cat sep (sepBy sep xs))

concatD : List Doc -> Doc
concatD [] = Nil
concatD (d :: ds) = Cat d (concatD ds)

-- A forced newline then the content indented one step (match/do/where/record/
-- interface/impl bodies).
indentBlock : Doc -> Doc
indentBlock d = Nest 2 (Cat Hardline d)

-- ── Layout engine ─────────────────────────────────
-- mode = Flat | Broken ; a render item = (indent, mode, doc).

public export data Mode = Flat | Broken

public export data Item = Item Int Mode Doc

defaultWidth : Int
defaultWidth = 80

-- The FLAT expansion of a `Fill` — items separated by a single `Line` (a space
-- in Flat mode), with a leading separator iff the leading Bool is True.
fillFlatDoc : Bool -> List Doc -> Doc
fillFlatDoc _ [] = Nil
fillFlatDoc False ds = sepBy Line ds
fillFlatDoc True ds = Cat Line (sepBy Line ds)

hangInline : String -> Doc -> Doc
hangInline sep d = Cat (text sep) (Cat (text " ") d)

-- `d` with every breakable point taken flat, so the layout never moves text
-- off the line it starts on (hard newlines stay).
flatDoc : Doc -> Doc
flatDoc (Cat a b) = Cat (flatDoc a) (flatDoc b)
flatDoc (Nest j d) = Nest j (flatDoc d)
flatDoc (Group d) = flatDoc d
flatDoc Line = Text " "
flatDoc Softline = Nil
flatDoc (FlatAlt _ b) = flatDoc b
flatDoc (Alt a _) = flatDoc a
flatDoc (AltBelow _ a _) = flatDoc a
flatDoc (Whole d) = flatDoc d
flatDoc (Hang sep d) = flatDoc (hangInline sep d)
flatDoc (Fill sf ds) = flatDoc (fillFlatDoc sf ds)
flatDoc Nil = Nil
flatDoc (Text s) = Text s
flatDoc Hardline = Hardline
flatDoc BlankLine = BlankLine
flatDoc (LineComment c) = LineComment c

-- Does the flat layout of `items` fit in `w` columns before a newline?
fits : Int -> List Item -> Bool
fits w _
  | w < 0 = False
fits _ [] = True
fits w ((Item _ _ Nil) :: z) = fits w z
fits w ((Item i m (Cat a b)) :: z) = fits w (Item i m a :: Item i m b :: z)
fits w ((Item i m (Nest j d)) :: z) = fits w (Item (i + j) m d :: z)
fits w ((Item _ _ (Text s)) :: z) = fits (w - stringLength s) z
fits w ((Item _ Flat Line) :: z) = fits (w - 1) z
fits w ((Item _ Flat Softline) :: z) = fits w z
fits _ ((Item _ Broken Line) :: _) = True
fits _ ((Item _ Broken Softline) :: _) = True
fits _ ((Item _ Broken Hardline) :: _) = True
fits _ ((Item _ Flat Hardline) :: _) = False
fits _ ((Item _ Broken BlankLine) :: _) = True
fits _ ((Item _ Flat BlankLine) :: _) = False
-- A group keeps the mode it is met in: the candidate under measurement is
-- Flat all the way down, while a group among the items that FOLLOW it on the
-- line (still in the enclosing Broken mode) may break at its own first Line —
-- so a long sibling that will break for itself never forces an earlier
-- group open.
fits w ((Item i m (Group d)) :: z) = fits w (Item i m d :: z)
-- fits always measures a FLAT layout → take the flat alternative.
fits w ((Item i m (FlatAlt _ b)) :: z) = fits w (Item i m b :: z)
fits w ((Item i m (Alt a _)) :: z) = fits w (Item i m a :: z)
fits w ((Item i m (AltBelow n a b)) :: z) =
  if i + 2 + n <= defaultWidth then
    fits w (Item i m a :: z)
  else
    fits w (Item i m b :: z)
fits w ((Item i _ (Whole d)) :: z) = fits w (Item i Flat d :: z)
fits w ((Item i m (Hang sep d)) :: z) =
  fits w (Item i m (hangInline sep d) :: z)
-- A line comment ENDS the line.  A flat candidate that would put anything
-- after it on the same line cannot be flat; one that ends its line at the
-- comment fits (everything before it fit, and `go` renders what follows
-- broken — see the `LineComment` arm there).
fits _ ((Item _ Flat (LineComment _)) :: z) = restEndsLine z
fits _ ((Item _ Broken (LineComment _)) :: _) = True
fits w ((Item i m (Fill sf ds)) :: z) =
  fits w (Item i m (fillFlatDoc sf ds) :: z)

-- Would the items after a flat line comment start a new line before printing
-- anything else?  (A Broken-mode line does; flat text or a flat space does not.)
restEndsLine : List Item -> Bool
restEndsLine [] = True
restEndsLine ((Item _ _ Nil) :: z) = restEndsLine z
restEndsLine ((Item i m (Cat a b)) :: z) =
  restEndsLine (Item i m a :: Item i m b :: z)
restEndsLine ((Item i m (Nest j d)) :: z) = restEndsLine (Item (i + j) m d :: z)
restEndsLine ((Item _ _ (Text s)) :: z) =
  if s == "" then restEndsLine z else False
restEndsLine ((Item _ Flat Line) :: _) = False
restEndsLine ((Item _ Flat Softline) :: z) = restEndsLine z
restEndsLine ((Item _ Broken Line) :: _) = True
restEndsLine ((Item _ Broken Softline) :: _) = True
restEndsLine ((Item _ _ Hardline) :: _) = True
restEndsLine ((Item _ _ BlankLine) :: _) = True
restEndsLine ((Item i m (Group d)) :: z) = restEndsLine (Item i m d :: z)
restEndsLine ((Item i m (FlatAlt _ b)) :: z) = restEndsLine (Item i m b :: z)
restEndsLine ((Item i m (Alt a _)) :: z) = restEndsLine (Item i m a :: z)
restEndsLine ((Item i m (AltBelow _ a _)) :: z) = restEndsLine (Item i m a :: z)
restEndsLine ((Item i _ (Whole d)) :: z) = restEndsLine (Item i Flat d :: z)
restEndsLine ((Item i m (Hang sep d)) :: z) =
  restEndsLine (Item i m (hangInline sep d) :: z)
restEndsLine ((Item _ _ (LineComment _)) :: _) = False
restEndsLine ((Item i m (Fill sf ds)) :: z) =
  restEndsLine (Item i m (fillFlatDoc sf ds) :: z)

-- `n` spaces.  Indents up to `spaceRunLen` are one slice of a shared run (one
-- allocation); deeper ones chain whole runs.
spaceRunLen : Int
spaceRunLen = 64

spaceRun : String
spaceRun = stringFromChars (arrayMake spaceRunLen ' ')

spaces : Int -> String
spaces n
  | n <= 0 = ""
  | n <= spaceRunLen = stringSlice 0 n spaceRun
  | otherwise = spaceRun ++ spaces (n - spaceRunLen)

newlineStr : Int -> String
newlineStr i = "\n" ++ spaces i

itemBroken : Item -> Item
itemBroken (Item i _ d) = Item i Broken d

-- The render loop: returns the accumulated output pieces (stringConcat'd once).
go : Int -> List Item -> List String
go _ [] = []
go col ((Item _ _ Nil) :: z) = go col z
go col ((Item i m (Cat a b)) :: z) = go col (Item i m a :: Item i m b :: z)
go col ((Item i m (Nest j d)) :: z) = go col (Item (i + j) m d :: z)
go col ((Item _ _ (Text s)) :: z) = s :: go (col + stringLength s) z
go col ((Item _ Flat Line) :: z) = " " :: go (col + 1) z
go col ((Item _ Flat Softline) :: z) = go col z
go _ ((Item i Broken Line) :: z) = newlineStr i :: go i z
go _ ((Item i Broken Softline) :: z) = newlineStr i :: go i z
go _ ((Item i _ Hardline) :: z) = newlineStr i :: go i z
go _ ((Item _ _ BlankLine) :: z) = "\n" :: go 0 z
go col ((Item i _ (Group d)) :: z) =
  let flat = Item i Flat d :: z
  if fits (defaultWidth - col) flat then
    go col flat
  else
    go col (Item i Broken d :: z)
-- FlatAlt: in Flat mode render the flat alternative `b`; in Broken mode render `a`.
go col ((Item i Flat (FlatAlt _ b)) :: z) = go col (Item i Flat b :: z)
go col ((Item i Broken (FlatAlt a _)) :: z) = go col (Item i Broken a :: z)
go col ((Item i Flat (Alt a _)) :: z) = go col (Item i Flat a :: z)
go col ((Item i Broken (Alt a b)) :: z) =
  if fits (defaultWidth - col) (Item i Broken a :: z) then
    go col (Item i Broken a :: z)
  else
    go col (Item i Broken b :: z)
go col ((Item i m (AltBelow _ a b)) :: z) = go col (Item i m (Alt a b) :: z)
go col ((Item i _ (Whole d)) :: z) = go col (Item i Flat d :: z)
go col ((Item i Flat (Hang sep d)) :: z) =
  go col (Item i Flat (hangInline sep d) :: z)
go col ((Item i Broken (Hang sep d)) :: z) =
  let inline = hangInline sep d
  if fits (defaultWidth - col) (Item i Flat inline :: z) then
    go col (Item i Flat inline :: z)
  else if fits (defaultWidth - i - 2) (Item (i + 2) Flat d :: z) then
    go col (Item i Broken (Cat (text sep) (Nest 2 (Cat Line d))) :: z)
  else
    go col (Item i Broken inline :: z)
-- A `--` comment runs to the end of the line, so nothing may follow it there:
-- every pending item switches to Broken mode, and the next Line/Softline (a
-- separator, a closing bracket's) starts a fresh line.
go col ((Item _ _ (LineComment s)) :: z) =
  "  " ++ s :: go (col + 2 + stringLength s) (map itemBroken z)
-- Fill, Flat mode: identical to a plain space-separated sequence.
go col ((Item i Flat (Fill sf ds)) :: z) =
  go col (Item i Flat (fillFlatDoc sf ds) :: z)
-- Fill, Broken mode: greedy packing.  The FIRST item of the whole fill takes no
-- separator and no fits-check — it is already at the fresh indent.  Every
-- later item is preceded by a space if it still fits, else by a newline at the
-- indent.
go col ((Item _ Broken (Fill _ [])) :: z) = go col z
go col ((Item i Broken (Fill False (d :: ds))) :: z) =
  go col (Item i Flat d :: Item i Broken (Fill True ds) :: z)
go col ((Item i Broken (Fill True (d :: ds))) :: z) =
  let rest = Item i Flat d :: Item i Broken (Fill True ds) :: z
  if fits (defaultWidth - col - 1) [Item i Flat d] then
    " " :: go (col + 1) rest
  else
    newlineStr i :: go i rest

export
render : Doc -> String
render doc = stringConcat (go 0 [Item 0 Broken doc])

-- Render a Doc UNCONDITIONALLY flat — every Group/Line/Softline takes its flat
-- form regardless of width.  Used to measure a `match` scrutinee (see
-- `matchScrutineeDoc`).
goFlat : List Doc -> List String
goFlat [] = []
goFlat (Nil :: z) = goFlat z
goFlat ((Text s) :: z) = s :: goFlat z
goFlat (Line :: z) = " " :: goFlat z
goFlat (Softline :: z) = goFlat z
goFlat (Hardline :: z) = " " :: goFlat z
goFlat (BlankLine :: z) = " " :: goFlat z
goFlat ((Cat a b) :: z) = goFlat (a :: b :: z)
goFlat ((Nest _ d) :: z) = goFlat (d :: z)
goFlat ((Group d) :: z) = goFlat (d :: z)
goFlat ((FlatAlt _ b) :: z) = goFlat (b :: z)
goFlat ((Alt a _) :: z) = goFlat (a :: z)
goFlat ((AltBelow _ a _) :: z) = goFlat (a :: z)
goFlat ((Whole d) :: z) = goFlat (d :: z)
goFlat ((Hang sep d) :: z) = goFlat (hangInline sep d :: z)
goFlat ((LineComment s) :: z) = "  " ++ s :: goFlat z
goFlat ((Fill sf ds) :: z) = goFlat (fillFlatDoc sf ds :: z)

renderFlat : Doc -> String
renderFlat d = stringConcat (goFlat [d])

-- ── Comments ──────────────────────────────────────
-- `medaka fmt` sets the interior comments of the declaration being printed
-- (ascending by line) plus the line bound past which none of them belongs to
-- this declaration.  Every SEQUENCE the printer lays out — block statements,
-- match arms, guard arms, collection elements, record fields, application
-- arguments, chain operands, interface/impl methods — is printed as a list of
-- `Piece`s (source line span + doc builder), and `pieceDocs` attaches:
--   * every pending comment ABOVE a piece as its own line(s) before it;
--   * every pending non-standalone comment between a piece and the next as a
--     `LineComment` trailing that piece;
--   * standalone comments after the LAST piece as dangling lines;
--   * one blank line where the source had one or more.
-- A comment the walk never reaches stays pending; `medaka fmt` then falls back
-- to the declaration's source text so no comment is ever dropped.

-- line, column, lexeme, standalone (nothing but whitespace precedes it on its line)
public export data PComment = PComment Int Int String Bool

pcLine : PComment -> Int
pcLine (PComment l _ _ _) = l

pcText : PComment -> String
pcText (PComment _ _ t _) = t

pcCol : PComment -> Int
pcCol (PComment _ c _ _) = c

pcStandalone : PComment -> Bool
pcStandalone (PComment _ _ _ s) = s

-- last source line of a (possibly multi-line block) comment
pcEndLine : PComment -> Int
pcEndLine (PComment l _ t _) = l + countNewlines (stringToChars t) 0

countNewlines : Array Char -> Int -> Int
countNewlines cs i
  | i >= arrayLength cs = 0
  | arrayGetUnsafe i cs == '\n' = 1 + countNewlines cs (i + 1)
  | otherwise = countNewlines cs (i + 1)

commentsRef : Ref (List PComment)
commentsRef = Ref []

commentBoundRef : Ref Int
commentBoundRef = Ref 0

commentsUsedRef : Ref Int
commentsUsedRef = Ref 0

-- Install the pending comments for the next `printDecl` call.  `bound` is one
-- past the declaration's last source line.
export
setComments : List PComment -> Int -> Unit
setComments cs bound =
  commentsRef := cs
  commentBoundRef := bound
  declBoundRef := (bound, False)
  commentsUsedRef := 0

-- the declaration-level bound, or the closing line of the bracketed literal being
-- printed (`withinBrackets`): a sequence whose own bound is this one has nothing after
-- it there.  The flag is set while the next sequence printed is that literal's elements.
declBoundRef : Ref (Int, Bool)
declBoundRef = Ref (0, False)

-- The comments the last print did not place (and clear them).
export
takeLeftoverComments : Unit -> List PComment
takeLeftoverComments _ =
  let cs = !commentsRef
  commentsRef := []
  cs

-- How many comments the last print placed.
export
commentsPlaced : Unit -> Int
commentsPlaced _ = !commentsUsedRef

-- Pop every pending comment strictly above `line`.
popBefore : Int -> List PComment
popBefore line =
  let cs = !commentsRef
  match spanBefore line cs
    (mine, rest) =>
      commentsRef := rest
      commentsUsedRef := !commentsUsedRef + listLen mine
      mine

spanBefore : Int -> List PComment -> (List PComment, List PComment)
spanBefore _ [] = ([], [])
spanBefore line (c :: rest)
  | pcLine c < line = match spanBefore line rest
    (mine, left) => (c :: mine, left)
  | otherwise = ([], c :: rest)

-- Pop the pending NON-standalone comments on `line` at column `col` or later
-- (the trailing comments of a unit ending there).
popTrailingAt : Int -> Int -> List PComment
popTrailingAt line col =
  let cs = !commentsRef
  match partTrailing line col cs
    (mine, rest) =>
      commentsRef := rest
      commentsUsedRef := !commentsUsedRef + listLen mine
      mine

partTrailing : Int -> Int -> List PComment -> (List PComment, List PComment)
partTrailing line col xs0 = go xs0
  where
    go [] = ([], [])
    go (c :: rest)
      | pcLine c > line = ([], c :: rest)
      | pcLine c == line
        && not (pcStandalone c)
        && pcCol c >= col = match go rest
        (mine, left) => (c :: mine, left)
      | otherwise = match go rest
        (mine, left) => (mine, c :: left)

-- Pop the pending comments strictly above `line` that sit at column `col` or
-- deeper (the dangling comments of the sequence just printed).
popDanglingBefore : Int -> Int -> List PComment
popDanglingBefore line col =
  let cs = !commentsRef
  match partDangling line col cs
    (mine, rest) =>
      commentsRef := rest
      commentsUsedRef := !commentsUsedRef + listLen mine
      mine

partDangling : Int -> Int -> List PComment -> (List PComment, List PComment)
partDangling line col xs0 = go xs0
  where
    go [] = ([], [])
    go ((PComment cl cc t st) :: rest)
      | cl >= line = ([], PComment cl cc t st :: rest)
      | cc >= col = match go rest
        (mine, left) => (PComment cl cc t st :: mine, left)
      | otherwise = match go rest
        (mine, left) => (mine, PComment cl cc t st :: left)

-- Build a sub-document whose comments may not reach past line `b` (the start
-- line of whatever follows it): a condition before its `then` branch, a
-- let-in right-hand side before its body, a scrutinee before its arms.
withBound : Int -> (Unit -> Doc) -> Doc
withBound b mk =
  let saved = !commentBoundRef
  let narrowed = b > 0 && b < saved
  if narrowed then commentBoundRef := b
  let d = mk ()
  commentBoundRef := saved
  d

-- Build the sub-document of a literal whose closing bracket is on line `close`: its
-- comments are the ones above that line, those after its last element included.
withinBrackets : Int -> (Unit -> Doc) -> Doc
withinBrackets close mk =
  let saved = !declBoundRef
  if close > 0 then declBoundRef := (close, True)
  let d = withBound close mk
  declBoundRef := saved
  d

-- Build a sub-document inside which NO unit claims a comment: an `if`
-- condition, a guard, an unbracketed scrutinee, a let-in right-hand side, a map key.  A
-- comment inside one of those cannot be given its own line without splitting
-- the construct's keyword from its operand, so it stays pending and the
-- declaration falls back to its source text.
noClaimRef : Ref Bool
noClaimRef = Ref False

noClaimDoc : (Unit -> Doc) -> Doc
noClaimDoc mk =
  let saved = !noClaimRef
  noClaimRef := True
  let d = mk ()
  noClaimRef := saved
  d

-- Any pending comment whose line lies in [lo, hi]?
pendingWithin : Int -> Int -> Bool
pendingWithin lo hi = anyWithin lo hi !commentsRef

anyWithin : Int -> Int -> List PComment -> Bool
anyWithin lo hi xs0 = go xs0
  where
    go [] = False
    go (c :: rest) = pcLine c >= lo && pcLine c <= hi || go rest

-- ── Source spans ──────────────────────────────────
-- Where a node stands, from the `ELoc`/pattern locations inside it; all zero when it
-- carries none.
data Span = Span {
  startLine : Int,
  startCol : Int,
  endLine : Int,
  endCol : Int,
}

noSpan : Span
noSpan = Span 0 0 0 0

mergeSpan : Span -> Span -> Span
mergeSpan (a@(Span a1 c1 b1 d1)) (b@(Span a2 c2 b2 d2))
  | a1 == 0 = b
  | a2 == 0 = a
  | otherwise = match earliest (a1, c1) (a2, c2)
    (sl, sc) => match latest (b1, d1) (b2, d2)
      (el, ec) => Span sl sc el ec

earliest : (Int, Int) -> (Int, Int) -> (Int, Int)
earliest (l1, c1) (l2, c2) =
  if l1 < l2 || l1 == l2 && c1 <= c2 then (l1, c1) else (l2, c2)

latest : (Int, Int) -> (Int, Int) -> (Int, Int)
latest (l1, c1) (l2, c2) =
  if l1 > l2 || l1 == l2 && c1 >= c2 then (l1, c1) else (l2, c2)

spansOf : (a -> Span) -> List a -> Span
spansOf _ [] = noSpan
spansOf f [x] = f x
spansOf f (x :: xs) = mergeSpan (f x) (spansOf f xs)

locSpan : Loc -> Span
locSpan (Loc _ sl sc el ec) = Span sl sc el ec

-- A node whose children include patterns merges their spans too; any other
-- node spans its sub-expressions.
exprSpan : Expr -> Span
exprSpan (ELoc l _) = locSpan l
exprSpan (ELam pats body) = mergeSpan (spansOf patSpan pats) (exprSpan body)
exprSpan (ELet _ _ p rhs body) =
  mergeSpan (patSpan p) (mergeSpan (exprSpan rhs) (exprSpan body))
exprSpan (EMatch sc arms) = mergeSpan (exprSpan sc) (spansOf armSpan arms)
exprSpan (ELetGroup binds body) =
  mergeSpan (spansOf letBindSpan binds) (exprSpan body)
exprSpan (EBlock stmts) = spansOf stmtSpan stmts
exprSpan (EDo _ stmts) = spansOf stmtSpan stmts
exprSpan (EGuards arms) = spansOf guardArmSpan arms
exprSpan e = spansOf exprSpan (childExprs e)

kvSpan : (Expr, Expr) -> Span
kvSpan (k, v) = mergeSpan (exprSpan k) (exprSpan v)

letBindSpan : LetBind -> Span
letBindSpan (LetBind _ clauses _ _) = spansOf clauseSpan clauses

clauseSpan : FunClause -> Span
clauseSpan (FunClause pats body) =
  mergeSpan (spansOf patSpan pats) (exprSpan body)

patSpan : Pat -> Span
patSpan (PVar _ l _) = locSpan l
patSpan (PAs _ l _ p) = mergeSpan (locSpan l) (patSpan p)
patSpan (PCon _ _ ps) = spansOf patSpan ps
patSpan (PCons a b) = mergeSpan (patSpan a) (patSpan b)
patSpan (PTuple ps) = spansOf patSpan ps
patSpan (PList ps) = spansOf patSpan ps
patSpan (PRec _ _ fs _) = spansOf recPatFieldSpan fs
patSpan (POr ps) = spansOf patSpan ps
patSpan (PLoc _ p) = patSpan p
patSpan (PAnn p t) = match firstTyLoc t
  Some l => mergeSpan (patSpan p) (locSpan l)
  None => patSpan p
patSpan _ = noSpan

recPatFieldSpan : RecPatField -> Span
recPatFieldSpan (RecPatField _ l _ q) = match q
  Some p => mergeSpan (locSpan l) (patSpan p)
  None => locSpan l

guardSpan : Guard -> Span
guardSpan (GBool e) = exprSpan e
guardSpan (GBind p e) = mergeSpan (patSpan p) (exprSpan e)

armSpan : Arm -> Span
armSpan (Arm p gs body) =
  mergeSpan (patSpan p) (mergeSpan (spansOf guardSpan gs) (exprSpan body))

guardArmSpan : GuardArm -> Span
guardArmSpan (GuardArm gs body) =
  mergeSpan (spansOf guardSpan gs) (exprSpan body)

stmtSpan : DoStmt -> Span
stmtSpan (DoExpr e) = exprSpan e
stmtSpan (DoBind p e) = mergeSpan (patSpan p) (exprSpan e)
stmtSpan (DoLet _ _ p e _) = mergeSpan (patSpan p) (exprSpan e)
stmtSpan (DoAssign _ e) = exprSpan e

-- ── Pieces: sequences with comments and blank lines ──────────────────────

-- A layout unit: its source span (start line, start column, end line, end
-- column) and its doc builder.
data Piece = Piece Int Int Int Int (Unit -> Doc)

-- A rendered piece: whether a blank line precedes it, and its doc with any
-- leading/trailing comments folded in.
data PieceOut = PieceOut Bool Doc

pieceOutDoc : PieceOut -> Doc
pieceOutDoc (PieceOut _ d) = d

exprPiece : Expr -> Piece
exprPiece e = match exprSpan e
  Span s sc en ec => Piece s sc en ec (_ => printExpr precTop e)

-- Render the pieces in order.  `sepAfter isLast` is glued right after each
-- piece's doc, BEFORE its trailing comment (a comma must precede `-- note`).
-- An expression-level sequence (elements, arguments, operands): a standalone
-- comment after its LAST piece belongs to it only when indented STRICTLY
-- deeper than its first piece — one at the same column documents the
-- enclosing sequence's next unit (the next list element, say), whose first
-- token shares that column.  In a literal whose closing bracket bounds its comments
-- (`withinBrackets`) nothing follows its last piece, so there the column is enough.
pieceDocs : (Bool -> Doc) -> List Piece -> List PieceOut
pieceDocs sepAfter ps =
  let (bound, bracketed) = !declBoundRef
  declBoundRef := (bound, False)
  let deeper = if bracketed then 0 else 1
  pieceDocsGo sepAfter (firstPieceCol ps + deeper) 0 ps

-- A statement-level sequence (statements, arms, guards, methods, clauses):
-- one line per piece, so a trailing standalone comment AT the pieces' column
-- is still inside the sequence.
pieceDocsHard : List Piece -> List PieceOut
pieceDocsHard ps =
  bracketed False (_ => pieceDocsGo noSep (firstPieceCol ps) 0 ps)

firstPieceCol : List Piece -> Int
firstPieceCol ((Piece _ sc _ _ _) :: _) = sc
firstPieceCol [] = 0

-- `dangCol` is the column a standalone comment after the LAST piece must reach
-- to belong to this sequence; a shallower one is left for the enclosing
-- sequence's next unit.  Such a comment is claimed at all only when nothing
-- follows this sequence in the declaration — otherwise the enclosing
-- sequence's next unit takes it as its leading comment.
pieceDocsGo : (Bool -> Doc) -> Int -> Int -> List Piece -> List PieceOut
pieceDocsGo sepAfter dangCol prevEnd0 pieces = go prevEnd0 pieces
  where
    go _ [] = []
    go prevEnd ((Piece s _sc en ec mk) :: rest) =
      let isLast = isEmptyL rest
      let bound = !commentBoundRef
      let nextStart = match rest
        (Piece s2 _ _ _ _) :: _ => if s2 > 0 then s2 else bound
        [] => bound
      let claim = not !noClaimRef
      let leading = if claim && s > 0 then popBefore s else []
      let firstLine = match leading
        c :: _ => pcLine c
        [] => s
      let blankBefore = prevEnd > 0 && s > 0 && firstLine - prevEnd >= 2
      let leadDoc = leadingCommentsDoc leading s
      -- The trailing comment is claimed BEFORE the piece's own sub-documents are
      -- built, so the OUTERMOST unit ending on that line owns it (an inner
      -- operand would otherwise put it inside a closing bracket) — and only when
      -- nothing else starts on that line after the piece, so the LAST unit on the
      -- line owns it (a condition never takes its `then` branch's comment).
      let trailing =
        if claim && en > 0 && nextStart > en then popTrailingAt en ec else []
      commentBoundRef := nextStart
      let d = mk ()
      commentBoundRef := bound
      let trailDoc = concatD (map (c => LineComment (pcText c)) trailing)
      let dangling =
        if claim && isLast && s > 0 && nextStart == fst !declBoundRef then
          popDanglingBefore nextStart dangCol
        else
          []
      let dangDoc = concatD (map (c => Cat Hardline (text (pcText c))) dangling)
      let out =
        Cat leadDoc (Cat d (Cat (sepAfter isLast) (Cat trailDoc dangDoc)))
      PieceOut blankBefore out :: go (if en > 0 then en else prevEnd) rest

-- Leading comments, one per line, each followed by a preserved blank line when
-- the source had one between it and what follows.
leadingCommentsDoc : List PComment -> Int -> Doc
leadingCommentsDoc [] _ = Nil
leadingCommentsDoc (c :: rest) s =
  let nextLine = match rest
    c2 :: _ => pcLine c2
    [] => s
  let gap = if nextLine - pcEndLine c >= 2 then BlankLine else Nil
  Cat (text (pcText c)) (Cat gap (Cat Hardline (leadingCommentsDoc rest s)))

noSep : Bool -> Doc
noSep _ = Nil

-- A lone unit that starts its own line (a branch, a body): the same comment
-- handling as a one-piece sequence.
soloDoc : Expr -> (Unit -> Doc) -> Doc
soloDoc e mk = match exprSpan e
  Span s sc en ec => joinLine (pieceDocs noSep [Piece s sc en ec mk])

commaSep : Bool -> Doc
commaSep isLast = if isLast then trailingCommaDoc else text ","

-- Statements / arms: Hardline-separated, blank lines preserved.
joinHard : List PieceOut -> Doc
joinHard [] = Nil
joinHard ((PieceOut _ d) :: rest) = Cat d (joinHardRest rest)

joinHardRest : List PieceOut -> Doc
joinHardRest [] = Nil
joinHardRest ((PieceOut blank d) :: rest) =
  Cat
    (if blank then BlankLine else Nil)
    (Cat Hardline (Cat d (joinHardRest rest)))

-- Elements: Line-separated (a space when flat, a newline when broken).
joinLine : List PieceOut -> Doc
joinLine [] = Nil
joinLine ((PieceOut _ d) :: rest) =
  Cat d (concatD (map (p => Cat Line (pieceOutDoc p)) rest))

-- Did any piece pick up a comment?  (Decides fill vs. explode.)
anyCommented : List Piece -> Bool
anyCommented [] = False
anyCommented ps =
  let lo = (spansOf pieceSpan ps).startLine
  lo > 0 && pendingWithin lo (!commentBoundRef - 1)

pieceSpan : Piece -> Span
pieceSpan (Piece s sc en ec _) = Span s sc en ec

-- Are the lines being printed directly between brackets, where their indentation
-- means nothing?  A block or a separator's body between them has lines of its own.
bracketedRef : Ref Bool
bracketedRef = Ref False

bracketed : Bool -> (Unit -> a) -> a
bracketed inside mk =
  let saved = !bracketedRef
  bracketedRef := inside
  let made = mk ()
  bracketedRef := saved
  made

-- ── Delimited sequences ───────────────────────────

-- `open item, item, … close`: one line when it fits; else one item per line
-- with a trailing comma (`forced` = the source carried a trailing comma, which
-- pins the exploded form).
delimitedPieces : String -> String -> Bool -> List Piece -> Doc
delimitedPieces open_ close_ _ [] = Cat (text open_) (text close_)
delimitedPieces open_ close_ forced ps =
  let outs = bracketed True (_ => pieceDocs commaSep ps)
  group
    (Cat
      (text open_)
      (Cat
        (nest (Cat (if forced then Hardline else Softline) (joinLine outs)))
        (Cat Softline (text close_))))

-- Like `delimitedPieces`, but the items PACK to the width when the literal does
-- not fit (`[1, 2, 3, …` wrapped at 80).  No trailing comma in the packed form,
-- so the author's choice between packed and one-per-line is exactly whether
-- the source ends the list with a comma.
filledDocs : String -> String -> List Doc -> Doc
filledDocs open_ close_ [] = Cat (text open_) (text close_)
filledDocs open_ close_ items =
  group
    (Cat
      (text open_)
      (Cat
        (nest (Cat Softline (Fill False (commaJoinFill items))))
        (Cat Softline (text close_))))

-- Glue a `,` onto every item but the last: the fill's SEPARATOR is whitespace
-- only, so the comma has to travel with the item it follows.
commaJoinFill : List Doc -> List Doc
commaJoinFill [] = []
commaJoinFill [d] = [d]
commaJoinFill (d :: ds) = Cat d (text ",") :: commaJoinFill ds

-- brace-delimited sequence with inner padding (`{ a = 1, b = 2 }`).
bracedPieces : String -> Bool -> List Piece -> Doc
bracedPieces open_ _ [] = Cat (text open_) (text "}")
bracedPieces open_ forced ps = bracedAfter (text open_) forced ps

bracedAfter : Doc -> Bool -> List Piece -> Doc
bracedAfter openD forced ps =
  let outs = bracketed True (_ => pieceDocs commaSep ps)
  group
    (Cat
      openD
      (Cat
        (nest (Cat (if forced then Hardline else Line) (joinLine outs)))
        (Cat Line (text "}"))))

-- ── Magic trailing comma ──────────────────────────
-- The parser records every trailing comma it consumed as the end position of
-- the bracket that follows it (`recordTrailingComma`); `medaka fmt` installs
-- them here.  A collection literal that ends at one of them explodes one
-- element per line.

-- Sorted by (line, col) so each literal's lookup is a binary search; a scan
-- per literal made a file with N literals cost N x commas.
trailingCommasRef : Ref (Array (Int, Int))
trailingCommasRef = Ref (arrayFromList [])

export
setTrailingCommas : List (Int, Int) -> Unit
setTrailingCommas cs = trailingCommasRef := arrayFromList (sortBy cmpPos cs)

cmpPos : (Int, Int) -> (Int, Int) -> Ordering
cmpPos (l1, c1) (l2, c2) = if l1 == l2 then compare c1 c2 else compare l1 l2

-- number of entries strictly before (line, col)
posLowerBound : Array (Int, Int) -> Int -> Int -> Int
posLowerBound arr line col =
  partitionPoint ((l, c) => l < line || l == line && c < col) arr

-- Set while the hole of an interpolated string is printed: its text stays on the
-- string's line, so no trailing comma explodes a literal there.
inHoleRef : Ref Bool
inHoleRef = Ref False

-- Does the literal at `loc` (its own ELoc) end with a source trailing comma?
literalForced : Option Loc -> Bool
literalForced (Some (Loc _ _ _ el ec)) =
  let arr = !trailingCommasRef
  let i = posLowerBound arr el ec
  not !inHoleRef && i < arrayLength arr && arr[i] == (el, ec)
literalForced None = False

-- ── Literals ──────────────────────────────────────

-- A char literal's body. A character that reads as nothing between two
-- quotes, or as an ordinary space, is written as its escape.
escapeCharLit : String -> String
escapeCharLit c = match shortCharEscape c
  Some escaped => escaped
  None =>
    let cs = stringToChars c
    if arrayLength cs == 1 && hiddenAlone (charCode (arrayGetUnsafe 0 cs)) then
      unicodeEscape (charCode (arrayGetUnsafe 0 cs))
    else
      c

-- The escapes a char literal and a byte literal share.
shortCharEscape : String -> Option String
shortCharEscape c
  | c == "'" = Some "\\'"
  | c == "\\" = Some "\\\\"
  | c == "\n" = Some "\\n"
  | c == "\t" = Some "\\t"
  | c == "\r" = Some "\\r"
  | c == "\0" = Some "\\0"
  | otherwise = None

-- A byte literal body: the char-literal escapes, then printable ASCII as itself,
-- everything else as `\xNN` in uppercase hex.
escapeByteLit : Int -> String
escapeByteLit n = match charFromCode n
  Some c =>
    let s = charToStr c
    match shortCharEscape s
      Some escaped => escaped
      None => if n >= 32 && n < 127 then s else byteHexEscape n
  None => byteHexEscape n

byteHexEscape : Int -> String
byteHexEscape n = "\\x" ++ Hex.encodeUpper (B.fromArrayAssumeByteDomain [|n|])

-- `\u{...}` with an even number of hex digits.
unicodeEscape : Int -> String
unicodeEscape n = "\\u{\{codeHex n}}"

codeHex : Int -> String
codeHex n =
  if n < 256 then escOneHex2 n else codeHex (n / 256) ++ escOneHex2 (n % 256)

-- String-literal escaping: quote, backslash, \n \t \r, NUL, and every other
-- character `hiddenInSource` names as `\u{XX}`, never the raw character (a
-- raw NUL once landed in this file's own source and made it invisible to grep).
-- A string made only of characters that are hidden alone has no running text
-- to carry them, so it is written as a char literal of each would be.
escStringLit : String -> String
escStringLit s =
  let cs = stringToChars s
  let hidden = if allHiddenAlone cs 0 then hiddenAlone else hiddenInSource
  "\"" ++ stringConcat (escSChars hidden cs) ++ "\""

-- Every character of [cs] from [i] on is hidden alone, and there is one.
allHiddenAlone : Array Char -> Int -> Bool
allHiddenAlone cs i
  | i >= arrayLength cs = i > 0
  | otherwise =
    hiddenAlone (charCode (arrayGetUnsafe i cs)) && allHiddenAlone cs (i + 1)

escSChars : (Int -> Bool) -> Array Char -> List String
escSChars hidden cs = go 0
  where
    go i
      | i >= arrayLength cs = []
      | otherwise = escSOne hidden (arrayGetUnsafe i cs) :: go (i + 1)

-- `escOne` in compiler/support/util.mdk escapes for the dumps and messages
-- that module renders and stops at the C0 controls; this one writes source,
-- where every character a reader cannot see is escaped too.
escSOne : (Int -> Bool) -> Char -> String
escSOne hidden c
  | c == '\\' = "\\\\"
  | c == '"' = "\\\""
  | c == '\n' = "\\n"
  | c == '\t' = "\\t"
  | c == '\r' = "\\r"
  | c == '\0' = "\\0"
  | hidden (charCode c) = unicodeEscape (charCode c)
  | otherwise = charToStr c

printLit : Lit -> Doc
printLit (LInt n) = text (intToString n)
-- `floatToString` renders a whole-valued float as `N.` (no fractional digit),
-- which is not a parseable literal; append `0` so `1.0` round-trips.
printLit (LFloat f) =
  let s = floatToString f
  let n = stringLength s
  text (if n > 0 && stringSlice (n - 1) n s == "." then s ++ "0" else s)
printLit (LString s) = text (escStringLit s)
printLit (LChar c) = text ("'" ++ escapeCharLit c ++ "'")
printLit (LByte n) = text ("b'" ++ escapeByteLit n ++ "'")
printLit (LBool b) = text (if b then "True" else "False")
printLit LUnit = text "()"
printLit (LU64 hi lo) = text ("0x" ++ u64HalvesHex hi lo)
printLit (LI64 hi lo) = text (i64HalvesLiteral hi lo)

isNegLit : Lit -> Bool
isNegLit (LInt n) = n < 0
isNegLit (LFloat f) =
  let s = floatToString f
  stringLength s > 0 && stringSlice 0 1 s == "-"
isNegLit (LI64 hi _) = hi >= 2147483648
isNegLit _ = False

-- ── Types ─────────────────────────────────────────

-- The bare tuple type constructors round-trip as `(,)`/`(,,)`/… — the parser
-- lowers those to `TyCon "__tupleN__"`, so the printer must render that
-- internal name back to the surface spelling.
tyConSurface : String -> String
tyConSurface "__tuple2__" = "(,)"
tyConSurface "__tuple3__" = "(,,)"
tyConSurface "__tuple4__" = "(,,,)"
tyConSurface "__tuple5__" = "(,,,,)"
tyConSurface "__tuple6__" = "(,,,,,)"
tyConSurface "__tuple7__" = "(,,,,,,)"
tyConSurface "__tuple8__" = "(,,,,,,,)"
tyConSurface n = n

printType : Ty -> Doc
printType (TyCon { tyConName = n }) = text (tyConSurface n)
printType (TyVar n) = text n
printType (TyApp a b) =
  Cat (printTypeAppLhs a) (Cat (text " ") (printTypeAtom b))
printType (TyFun a b) =
  Cat (printTypeFunLhs a) (Cat (text " -> ") (printType b))
printType (TyTuple ts) =
  Cat (text "(") (Cat (sepBy (text ", ") (map printType ts)) (text ")"))
printType (TyEffect es tail t) =
  let inside = effectInside es tail
  Cat (text "<") (Cat inside (Cat (text "> ") (printRowResult t)))
printType (TyRow [] (a :: b :: rest) _) =
  Cat (text "(") (Cat (text (joinWith " | " (a :: b :: rest))) (text ")"))
printType (TyRow es tail _) =
  Cat (text "<") (Cat (effectInside es tail) (text ">"))
printType (TyAuth ps _) = text (authTermsSurface escStringLit ps)
printType (TyConstrained cs t) =
  Cat (constraintsDoc cs) (Cat (text " => ") (printType t))
printType (TyNamed n t d) =
  Cat
    (text "(")
    (Cat
      (text n)
      (Cat (text " : ") (Cat (printType t) (text "\{binderDomainSurface d})"))))
-- `Result String @a` qualifies the whole application, so an application
-- needs no parentheses under the qualifier.
printType (TyQual t ns _) =
  Cat (printTypeAppLhs t) (text " \{qualifierSource escStringLit ns}")

constraintsDoc : List Constraint -> Doc
constraintsDoc [c] = printConstraint c
constraintsDoc cs =
  Cat (text "(") (Cat (sepBy (text ", ") (map printConstraint cs)) (text ")"))

-- A type in SIGNATURE position: one line when it fits, else one arrow per
-- line with the arrow TRAILING (`A ->` / `B ->` / `C`), the constraint list
-- ending the first line (`name : (C a) =>`).  A function type nested in an
-- argument stays flat.
sigTypeDoc : Ty -> Doc
sigTypeDoc (TyConstrained cs t) =
  group
    (Cat
      (constraintsDoc cs)
      (Cat (text " =>") (nest (Cat Line (arrowChain t)))))
sigTypeDoc t = group (nest (arrowChain t))

arrowChain : Ty -> Doc
arrowChain (TyFun a b) =
  Cat (printTypeFunLhs a) (Cat (text " ->") (Cat Line (arrowChain b)))
arrowChain t = printType t

effectInside : List EffAtomTy -> List String -> Doc
effectInside es [] = sepBy (text ", ") (map effAtomDoc es)
effectInside [] tails = text (joinWith " | " tails)
effectInside es tails =
  Cat
    (sepBy (text ", ") (map effAtomDoc es))
    (Cat (text " | ") (text (joinWith " | " tails)))

-- one row atom as a Doc: the label, or label + space + its written parameter.
effAtomDoc : EffAtomTy -> Doc
effAtomDoc a = text (effAtomSurface escStringLit a)

printConstraint : Constraint -> Doc
printConstraint (Constraint { constraintHead = iface, constraintArgs = args }) =
  Cat (text iface) (concatD (map (a => Cat (text " ") (printTypeAtom a)) args))

-- The type a row wraps: `<L p> String @p` parses as the row over the
-- qualified type, so a qualifier needs no parentheses there (it does as the
-- head of an application, `(Result String @a) E`).
printRowResult : Ty -> Doc
printRowResult (TyQual t ns l) = printType (TyQual t ns l)
printRowResult t = printTypeAppLhs t

printTypeAtom : Ty -> Doc
printTypeAtom (TyCon { tyConName = n }) = text (tyConSurface n)
printTypeAtom (TyVar n) = text n
printTypeAtom (TyTuple ts) = printType (TyTuple ts)
-- A bare row atom is already a complete atom (`<Stdout>`) — print it bare.
printTypeAtom (TyRow es tail loc) = printType (TyRow es tail loc)
printTypeAtom (TyAuth p loc) = printType (TyAuth p loc)
-- A binder already carries its own parentheses.
printTypeAtom (TyNamed n t d) = printType (TyNamed n t d)
-- A `TyEffect` in argument position keeps its parentheses: its wrapped type can
-- be a genuine payload (`Foo (<Stdout> Int)`), and nothing in the AST
-- distinguishes that from the pre-#997 filler spelling — dropping the parens
-- would silently drop a real type.
printTypeAtom t = Cat (text "(") (Cat (printType t) (text ")"))

printTypeFunLhs : Ty -> Doc
printTypeFunLhs (TyFun a b) =
  Cat (text "(") (Cat (printType (TyFun a b)) (text ")"))
printTypeFunLhs (TyConstrained cs t) =
  Cat (text "(") (Cat (printType (TyConstrained cs t)) (text ")"))
-- `<L> a -> b` reads as the row over the whole arrow.
printTypeFunLhs (TyEffect es tail t) =
  Cat (text "(") (Cat (printType (TyEffect es tail t)) (text ")"))
printTypeFunLhs t = printType t

-- Left operand of a TyApp: a nested TyApp prints bare; anything else as an atom.
printTypeAppLhs : Ty -> Doc
printTypeAppLhs (TyApp a b) = printType (TyApp a b)
printTypeAppLhs t = printTypeAtom t

-- ── Patterns ──────────────────────────────────────

printPat : Pat -> Doc
printPat (PVar x _ _) = text (if x == guardMissName then "_" else x)
printPat PWild = text "_"
printPat (PLoc _ p) = printPat p
printPat (PLit l) = printLit l
printPat (PCon c _ []) = text c
printPat (PCon c _ pats) =
  Cat
    (text "(")
    (Cat
      (text c)
      (Cat
        (concatD (map (p => Cat (text " ") (printPatAtom p)) pats))
        (text ")")))
printPat (PCons a b) =
  Cat (printPatAtom a) (Cat (text " :: ") (printPatNoBareOr b))
printPat (PTuple ps) =
  Cat (text "(") (Cat (sepBy (text ", ") (map printPatArm ps)) (text ")"))
printPat (PList ps) =
  Cat (text "[") (Cat (sepBy (text ", ") (map printPatListElem ps)) (text "]"))
printPat (POr ps) = sepBy (text " | ") (map printPatArm ps)
printPat (PAs x _ _ inner) = Cat (text x) (Cat (text "@") (printPatAtom inner))
printPat (PRec name _ [] False) = text (name ++ " {}")
printPat (PRec name _ fields rest) =
  let fieldDocs = map recPatFieldDoc fields
  let all = if rest then fieldDocs ++ [text "..."] else fieldDocs
  Cat (text name) (Cat (text " { ") (Cat (sepBy (text ", ") all) (text " }")))
printPat (PRng lo hi incl) =
  Cat (printLit lo) (Cat (text (if incl then "..=" else "..")) (printLit hi))
-- Always parenthesized: the parser reads an annotation only inside parentheses
-- in a binding position.
printPat (PAnn p t) =
  Cat
    (text "(")
    (Cat (printPatListElem p) (Cat (text " : ") (Cat (printType t) (text ")"))))

recPatFieldDoc : RecPatField -> Doc
recPatFieldDoc (RecPatField k _ _ None) = text k
recPatFieldDoc (RecPatField k _ _ (Some q)) =
  Cat (text k) (Cat (text " = ") (printPatNoBareOr q))

-- PCon with args already self-parenthesizes in printPat, so it is atom-safe.
-- A PRec with fields is NOT self-delimiting, so in atom position it must be
-- parenthesized.
printPatAtom : Pat -> Doc
printPatAtom (PVar x l bid) = printPat (PVar x l bid)
printPatAtom PWild = printPat PWild
printPatAtom (PLoc _ p) = printPatAtom p
printPatAtom (PLit l) = printPat (PLit l)
printPatAtom (PCon c org ps) = printPat (PCon c org ps)
printPatAtom (PTuple ps) = printPat (PTuple ps)
printPatAtom (PList ps) = printPat (PList ps)
printPatAtom (PRec n org fs r) =
  Cat (text "(") (Cat (printPat (PRec n org fs r)) (text ")"))
printPatAtom (PRng lo hi incl) = printPat (PRng lo hi incl)
printPatAtom (PAnn p t) = printPat (PAnn p t)
printPatAtom p = Cat (text "(") (Cat (printPat p) (text ")"))

-- The parameters of a lambda.  A constructor name in front takes the atoms after it as
-- its arguments, so a first parameter that is only a name keeps its parentheses when
-- others follow.
lamParamsDoc : List Pat -> Doc
lamParamsDoc (p :: rest@(_ :: _)) =
  let first =
    if isBareCtorPat p then
      Cat (text "(") (Cat (printPat p) (text ")"))
    else
      printPatAtom p
  sepBy (text " ") (first :: map printPatAtom rest)
lamParamsDoc pats = sepBy (text " ") (map printPatAtom pats)

isBareCtorPat : Pat -> Bool
isBareCtorPat (PLoc _ p) = isBareCtorPat p
isBareCtorPat (PCon _ _ []) = True
isBareCtorPat (PLit (LBool _)) = True
isBareCtorPat _ = False

-- An or-pattern in a cons tail or a do-bind or guard-bind pattern needs its
-- parentheses.  In a list or a record field it may stand bare, and is printed in
-- parentheses all the same, so that `|` never competes with `,`.
printPatNoBareOr : Pat -> Doc
printPatNoBareOr (POr ps) = Cat (text "(") (Cat (printPat (POr ps)) (text ")"))
printPatNoBareOr (PLoc _ p) = printPatNoBareOr p
printPatNoBareOr p = printPat p

-- A pattern between brackets, or after `if let`.
printPatListElem : Pat -> Doc
printPatListElem (POr ps) = printPatNoBareOr (POr ps)
printPatListElem (PLoc _ p) = printPatListElem p
printPatListElem p = printPatArm p

-- Top-of-a-match-arm pattern: an outer constructor application stands alone, so
-- `Some i =>` needs no parens; nested args still route through printPatAtom.
printPatArm : Pat -> Doc
printPatArm (PCon c _ (p :: ps)) =
  Cat (text c) (concatD (map (q => Cat (text " ") (printPatAtom q)) (p :: ps)))
printPatArm (PLoc _ p) = printPatArm p
printPatArm p = printPat p

-- ── Expression precedence ─────────────────────────

precTop : Int
precTop = 0
precAssign : Int
precAssign = 1
precPipe : Int
precPipe = 2
precCompose : Int
precCompose = 3
precOr : Int
precOr = 4
precAnd : Int
precAnd = 5
precCmp : Int
precCmp = 6
precCons : Int
precCons = 7
precAppend : Int
precAppend = 8
precAdd : Int
precAdd = 9
precMul : Int
precMul = 10
precInfix : Int
precInfix = 11
precApp : Int
precApp = 12
precUnary : Int
precUnary = 13
precPostfix : Int
precPostfix = 14
precAtom : Int
precAtom = 15

binopPrec : String -> Int
binopPrec op
  | op == ":=" = precAssign
  | op == "|>" = precPipe
  | op == ">>" = precCompose
  | op == "<<" = precCompose
  | op == "||" = precOr
  | op == "&&" = precAnd
  | op == "==" = precCmp
  | op == "/=" = precCmp
  | op == "<" = precCmp
  | op == ">" = precCmp
  | op == "<=" = precCmp
  | op == ">=" = precCmp
  | op == "::" = precCons
  | op == "++" = precAppend
  | op == "+" = precAdd
  | op == "-" = precAdd
  | op == "*" = precMul
  | op == "/" = precMul
  | op == "%" = precMul
  | otherwise = precInfix

isRightAssoc : String -> Bool
isRightAssoc "::" = True
isRightAssoc ":=" = True
isRightAssoc _ = False

exprPrec : Expr -> Int
exprPrec (ELit l) = if isNegLit l then precUnary else precAtom
exprPrec (ENumLit n _ _) = if n < 0 then precUnary else precAtom
exprPrec (EWideLit _ _ _ _) = precAtom
exprPrec (EVar _) = precAtom
exprPrec (ERef _ _) = precAtom
exprPrec (EMethodRef _) = precAtom
exprPrec (EDictApp _) = precAtom
exprPrec (ETuple _) = precAtom
exprPrec (EArrayLit _) = precAtom
exprPrec (EListLit _) = precAtom
exprPrec (EMapLit _ _) = precAtom
exprPrec (ESetLit _ _) = precAtom
exprPrec (EStringInterp _) = precAtom
exprPrec (ERecordCreate _ _ _) = precAtom
exprPrec (ERecordUpdate _ _ _) = precAtom
exprPrec (EVariantUpdate _ _ _ _) = precAtom
exprPrec (ERangeList _ _ _) = precAtom
exprPrec (ERangeArray _ _ _) = precAtom
exprPrec (ESlice _ _ _ _) = precAtom
exprPrec (EFieldAccess _ _ _) = precPostfix
exprPrec (EIndex _ _) = precPostfix
exprPrec (EUnOp _ _ _) = precUnary
exprPrec (EApp _ _) = precApp
exprPrec (EInfix _ _ _) = precInfix
exprPrec (EBinOp op _ _ _) = binopPrec op
exprPrec (ESection _) = precAtom
exprPrec (EAsPat _ _) = precApp
exprPrec (EOrPat _) = precAtom
exprPrec (ELam _ _) = precTop
exprPrec (ELet _ _ _ _ _) = precTop
exprPrec (ELetGroup _ _) = precTop
exprPrec (EIf _ _ _) = precTop
exprPrec (EMatch _ _) = precTop
exprPrec (EBlock _) = precTop
exprPrec (EDo _ _) = precTop
exprPrec (EAnnot _ _) = precTop
exprPrec (EHeadAnnot _ _) = precTop
exprPrec (EGuards _) = precTop
-- typed-pipeline-only nodes (never from the parser); give them atom precedence.
exprPrec (EVarAt _ _) = precAtom
exprPrec (EMethodAt _ _ _) = precAtom
exprPrec (EDictAt _ _ _) = precAtom
-- ELoc is transparent: the wrapper takes its child's precedence.
exprPrec (ELoc _ e) = exprPrec e
exprPrec (EDoOrigin _ e) = exprPrec e

-- the outermost ELoc of an expression, if any (a literal's own span)
-- ── Body shapes ───────────────────────────────────

-- A `match`/`do`: keeps its keyword on the separator line (`= match sc`, `= do`).
isKeywordBlock : Expr -> Bool
isKeywordBlock e = match stripLocE e
  EMatch _ _ => isNone (ifLetParts e)
  EDo _ _ => True
  _ => False

-- An `if let p = e then t else f`, which the parser reads as a two-arm `match`
-- whose second arm carries `guardMissName`, in its four parts.
ifLetParts : Expr -> Option (Pat, Expr, Expr, Expr)
ifLetParts e = match stripLocE e
  EMatch sc [Arm p [] t, Arm (PVar miss _ _) [] els] if miss
    == guardMissName => Some (p, sc, t, els)
  _ => None

isBareBlock : Expr -> Bool
isBareBlock e = match stripLocE e
  EBlock _ => True
  _ => False

isGuardsBody : Expr -> Bool
isGuardsBody e = match stripLocE e
  EGuards _ => True
  _ => False

-- A body whose printed form always spans multiple lines.
isUnitLit : Expr -> Bool
isUnitLit e = match stripLocE e
  ELit LUnit => True
  _ => False

-- A bracketed body that keeps its opener on the separator line when it must
-- break (`= [` / `= (` / `= Name {`).
isDelimitedBody : Expr -> Bool
isDelimitedBody e = match stripLocE e
  EListLit (_ :: _) => True
  EArrayLit (_ :: _) => True
  ETuple (_ :: _) => True
  ERecordCreate _ _ (_ :: _) => True
  ERecordUpdate _ _ _ => True
  EVariantUpdate _ _ _ _ => True
  EMapLit _ (_ :: _) => True
  ESetLit _ (_ :: _) => True
  _ => False

-- An argument that self-indents its own multi-line body when broken: a
-- lambda, a block, a literal, a bracketed `match`/`do`/`if`.
isHuggableArg : Expr -> Bool
isHuggableArg e = match stripLocE e
  ELam _ _ => True
  EBlock _ => True
  EDo _ _ => True
  EMatch _ _ => True
  EIf _ _ _ => True
  EListLit (_ :: _) => True
  EArrayLit (_ :: _) => True
  ETuple (_ :: _) => True
  ERecordCreate _ _ (_ :: _) => True
  ERecordUpdate _ _ _ => True
  EVariantUpdate _ _ _ _ => True
  EMapLit _ (_ :: _) => True
  ESetLit _ (_ :: _) => True
  _ => False

-- Does an application hug its last argument?  Only when every earlier
-- argument is simple (an atom or a flat application), so the hug's first line
-- stays readable.
appHugsLast : Expr -> Bool
appHugsLast e = match collectApp [] e
  (_, args) => match last args
    Some lastArg => isHuggableArg lastArg && allList isSimpleArg (initList args)
    None => False

isSimpleArg : Expr -> Bool
isSimpleArg e = not (isHuggableArg e)

-- ── Expressions ───────────────────────────────────

-- A fill "atom": a literal or a name — an element that never breaks, so a
-- list of them packs to the width instead of going one-per-line.
isFillAtom : Expr -> Bool
isFillAtom e = match stripLocE e
  ENumLit _ _ _ => True
  EWideLit _ _ _ _ => True
  ELit _ => True
  EVar _ => True
  ERef _ _ => True
  EMethodRef _ => True
  EDictApp _ => True
  EUnOp op inner _ => op == "-" && isFillAtom inner
  EApp _ _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EVarAt _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ELoc _ _ | EDoOrigin _ _ =>
    False

isFillable : List Expr -> Bool
isFillable es = listLen es >= 2 && allList isFillAtom es

-- `[…]` / `[|…|]`: exploded when the source pins it with a trailing comma;
-- packed when every element is an atom; else one element per line when broken.
collectionDoc : String -> String -> Option Loc -> List Expr -> Doc
collectionDoc open_ close_ loc es =
  let forced = literalForced loc
  let ps = map exprPiece es
  if not forced && isFillable es && not (anyCommented ps) then
    filledDocs open_ close_ (map (e => printExpr precTop e) es)
  else
    delimitedPieces open_ close_ forced ps

-- An operand that prints with its own leading `-`: after a prefix `-` it would
-- lex as the line comment `--`, so the operand is parenthesised.
startsWithMinus : Expr -> Bool
startsWithMinus e = match stripLocE e
  EUnOp op _ _ => op == "-"
  ENumLit n _ _ => n < 0
  ELit l => isNegLit l
  _ => False

printExpr : Int -> Expr -> Doc
printExpr minPrec e =
  if exprPrec e < minPrec then parenDoc e else printExprRaw None e

-- An expression in parentheses of its own.
parenDoc : Expr -> Doc
parenDoc e =
  let d = match ifLetParts e
    Some parts => group (ifLetDoc parts)
    None => printExprRaw None e
  Cat (text "(") (Cat d (text ")"))

-- Parentheses that are written only where the document breaks over lines.
bracketedWhenBroken : Doc -> Doc
bracketedWhenBroken d =
  group (Cat (FlatAlt (text "(") Nil) (Cat d (FlatAlt (text ")") Nil)))

-- The raw form; `loc` is the outermost ELoc seen on the way down (a literal's
-- own span, for the magic trailing comma).
doKeyword : Bool -> String
doKeyword True = "defer"
doKeyword False = "do"

printExprRaw : Option Loc -> Expr -> Doc
printExprRaw _ (ELit l) = printLit l
-- A number is printed as it was written, so its radix and separators survive
-- (`0xD800`, `1_000`); a synthesized one has no lexeme.
printExprRaw _ (ENumLit n _ lx) = text (if lx == "" then intToString n else lx)
printExprRaw _ (EWideLit hi lo _ lx) =
  text (if lx == "" then "0x" ++ u64HalvesHex hi lo else lx)
printExprRaw _ (EVar n) = text n
printExprRaw _ (ERef n _) = text n
printExprRaw _ (EMethodRef n) = text n
printExprRaw _ (EDictApp n) = text n
printExprRaw _ (EApp f x) = printAppSpine (EApp f x)
printExprRaw _ (ELam pats body) = Cat (lamParamsDoc pats) (sepBody " =>" body)
printExprRaw _ (e@(ELet _ isf pat rhs e2)) = match letBlockPieces e
  Some pieces => printBlockPieces pieces
  None => printELet isf pat rhs e2
printExprRaw _ (e@(ELetGroup bindings body)) = match letBlockPieces e
  Some pieces => printBlockPieces pieces
  None => letRecInDoc bindings body
printExprRaw _ (EIf c t e) = printIf c t e
printExprRaw _ (EBinOp op l r rf) = printBinOp (EBinOp op l r rf)
printExprRaw _ (EUnOp op e _) =
  -- `f !-1` reads as a subtraction from `f`.
  if startsWithMinus e || op == "!" && isTightDerefArg e then
    Cat (text op) (Cat (text "(") (Cat (printExpr precUnary e) (text ")")))
  else
    Cat (text op) (printExpr precUnary e)
printExprRaw _ (EFieldAccess e f _) =
  Cat (printExpr precPostfix e) (Cat (text ".") (text f))
printExprRaw loc (ERecordCreate n _ fs) =
  Cat
    (text n)
    (Cat
      (text " ")
      (bracedPieces "{" (literalForced loc) (map fieldAssignPiece fs)))
printExprRaw loc (ERecordUpdate e fs _) =
  let headD = Cat (text "{ ") (Cat (updateBaseDoc e) (text " |"))
  updatePieces headD loc e fs
printExprRaw loc (EVariantUpdate c _ e fs) =
  let headD =
    Cat (text c) (Cat (text " { ") (Cat (updateBaseDoc e) (text " |")))
  updatePieces headD loc e fs
printExprRaw loc (EArrayLit es) = collectionDoc "[|" "|]" loc es
printExprRaw loc (EListLit es) = collectionDoc "[" "]" loc es
printExprRaw loc (EMapLit n kvs) =
  Cat
    (text n)
    (Cat (text " ") (bracedPieces "{" (literalForced loc) (map mapKvPiece kvs)))
printExprRaw loc (ESetLit n es) =
  Cat
    (text n)
    (Cat
      (text " ")
      (bracedPieces "{" (literalForced loc) (map setElemPiece es)))
printExprRaw loc (ETuple es) =
  delimitedPieces "(" ")" (literalForced loc) (map exprPiece es)
printExprRaw _ (EIndex e i) =
  Cat (indexedDoc e) (Cat (text "[") (Cat (printExpr precTop i) (text "]")))
printExprRaw _ (EMatch sc arms) = match ifLetParts (EMatch sc arms)
  Some parts => bracketedWhenBroken (ifLetDoc parts)
  None => printMatch sc arms
printExprRaw _ (EGuards arms) = printGuardArms arms
printExprRaw _ (ESection (SecBare op _)) =
  Cat (text "(") (Cat (text op) (text ")"))
printExprRaw _ (ESection (SecRight op e _)) =
  Cat
    (text "(")
    (Cat (text op) (Cat (text " ") (Cat (printExpr precTop e) (text ")"))))
printExprRaw _ (ESection (SecLeft e op _)) =
  -- The operand binds as the left operand of `e op _` does.
  let prec = if isRightAssoc op then binopPrec op + 1 else binopPrec op
  Cat
    (text "(")
    (Cat (printExpr prec e) (Cat (text " ") (Cat (text op) (text " _)"))))
printExprRaw _ (EAsPat x e) =
  Cat (text x) (Cat (text "@") (printExpr precAtom e))
printExprRaw _ (EOrPat es) =
  Cat
    (text "(")
    (Cat (sepBy (text " | ") (map (printExpr precTop) es)) (text ")"))
printExprRaw _ (EBlock stmts) = printBlock stmts
printExprRaw _ (EDo d stmts) = Cat (text (doKeyword d)) (printBlock stmts)
-- A lambda, an `if` or a `let` would take the annotation into its last part.
printExprRaw _ (EAnnot e t) =
  Cat (printExpr precAssign e) (Cat (text " : ") (printType t))
printExprRaw _ (EHeadAnnot e _) = printExpr precTop e
printExprRaw _ (EInfix op l r) =
  Cat
    (printExpr (precInfix + 1) l)
    (Cat
      (text " `")
      (Cat (text op) (Cat (text "` ") (printExpr (precInfix + 1) r))))
printExprRaw _ (EStringInterp parts) =
  Cat (text "\"") (Cat (concatD (map interpPartDoc parts)) (text "\""))
printExprRaw _ (ERangeList lo hi incl) =
  Cat
    (text "[")
    (Cat
      (closedBefore lo (printExpr precTop lo))
      (Cat
        (text (if incl then "..=" else ".."))
        (Cat (printExpr precTop hi) (text "]"))))
printExprRaw _ (ERangeArray lo hi incl) =
  Cat
    (text "[|")
    (Cat
      (closedBefore lo (printExpr precTop lo))
      (Cat
        (text (if incl then "..=" else ".."))
        (Cat (printExpr precTop hi) (text "|]"))))
printExprRaw _ (ESlice e lo hi incl) =
  Cat
    (printExpr precPostfix e)
    (Cat
      (text ".[")
      (Cat
        (closedBefore lo (printExpr precTop lo))
        (Cat
          (text (if incl then "..=" else ".."))
          (Cat (printExpr precTop hi) (text "]")))))
-- typed-pipeline-only nodes: print the name / inner transparently.
printExprRaw _ (EVarAt n _) = text n
printExprRaw _ (EMethodAt n _ _) = text n
printExprRaw _ (EDictAt n _ _) = text n
-- ELoc is transparent: print the wrapped expr, remembering the span.
printExprRaw _ (ELoc l e) = printExprRaw (Some l) e
-- Desugar's `do` marker: a native property body is printed after desugaring,
-- so the marker is met here and prints as the lowered expression it wraps.
printExprRaw loc (EDoOrigin _ e) = printExprRaw loc e

-- What an index follows.  A `[` right after a `}` opens a list, not an index.
indexedDoc : Expr -> Doc
indexedDoc e =
  if endsWithBrace e then
    Cat (text "(") (Cat (printExpr precTop e) (text ")"))
  else
    printExpr precPostfix e

endsWithBrace : Expr -> Bool
endsWithBrace e = match stripLocE e
  ERecordCreate _ _ _ => True
  ERecordUpdate _ _ _ => True
  EVariantUpdate _ _ _ _ => True
  EMapLit _ _ => True
  ESetLit _ _ => True
  _ => False

-- The base of an update is read as a brace item is (`setElemPiece`), except that an
-- annotation needs no parentheses, and `|` follows it on its last line.
updateBaseDoc : Expr -> Doc
updateBaseDoc e =
  let prec = match stripLocE e
    EAnnot _ _ => precTop
    _ => if looserThanPipe e then precPipe else precTop
  let d = closedBefore e (noClaimDoc (_ => printExpr prec e))
  if docHasHardline d then d else text (renderFlat d)

updatePieces : Doc -> Option Loc -> Expr -> List FieldAssign -> Doc
updatePieces headD loc base fs =
  bracedAfter
    headD
    (literalForced loc)
    (map fieldAssignPiece (dottedAssigns base fs))

-- An update's assignments, a dotted path under the name it was written with.
dottedAssigns : Expr -> List FieldAssign -> List FieldAssign
dottedAssigns base fs = flatMap dotted fs
  where
    dotted (f@(FieldAssign k v)) = match v
      ERecordUpdate access inner _ if isPathThrough base f =>
        map
          ((FieldAssign step x) => FieldAssign "\{k}.\{step}" x)
          (dottedAssigns access inner)
      _ => [f]

fieldAssignPiece : FieldAssign -> Piece
fieldAssignPiece (FieldAssign k v) = match exprSpan v
  Span s sc en ec => match unitStartAt 4 s sc
    (s2, sc2) => Piece s2 sc2 en ec (_ => Cat (text k) (sepBody " =" v))

-- A brace item is read at the `|>` level, where `x => e` is a map entry and
-- `x : T` is not read at all, so a set element that prints as one of the looser
-- forms keeps its parentheses.  A keyword form (`if`, `match`) opens an atom and
-- needs none.
setElemPiece : Expr -> Piece
setElemPiece e = match exprSpan e
  Span s sc en ec =>
    let prec = if looserThanPipe e then precPipe else precTop
    Piece s sc en ec (_ => printExpr prec e)

looserThanPipe : Expr -> Bool
looserThanPipe e = match stripLocE e
  ELam _ _ | EAnnot _ _ | EBinOp ":=" _ _ _ => True
  _ => False

mapKvPiece : (Expr, Expr) -> Piece
mapKvPiece (k, v) = match kvSpan (k, v)
  Span s sc en ec => Piece s sc en ec (_ => mapKvDoc k v)

mapKvDoc : Expr -> Expr -> Doc
mapKvDoc k v =
  let kD = noClaimDoc (_ => printExpr precPipe k)
  Cat kD (Cat (text " => ") (printExpr precTop v))

-- An interpolated expression breaks only where its own syntax does: a `match`
-- keeps its arms on their lines, and everything else stays on the literal's.  The
-- outermost one flattens those nested in it.
interpPartDoc : InterpPart -> Doc
interpPartDoc (InterpStr s) = text (stringEscaped s)
interpPartDoc (InterpExpr e) =
  let saved = !inHoleRef
  inHoleRef := True
  let printed = printExpr precTop e
  let d = if saved then printed else flatDoc printed
  inHoleRef := saved
  Cat (text "\\{") (Cat d (text "}"))

-- Escapes backslash, quote, \n, \t and \r; a printable character is itself.
stringEscaped : String -> String
stringEscaped s = stringConcat (escSChars hiddenInSource (stringToChars s))

-- ── Separator + body ──────────────────────────────

-- The RHS after a separator (` =`, ` =>`, ` :=`): the one cascade described
-- at the top of this file.
sepBody : String -> Expr -> Doc
sepBody sep body = sepBodyAt False sep body

-- `sameLine` keeps a body that fits on one line on the separator's line, with
-- the `where` clause that follows it below. A body that holds a block cannot
-- be one line, and goes below the separator like any other.
sepBodyAt : Bool -> String -> Expr -> Doc
sepBodyAt sameLine sep body =
  bracketed False (_ => sepBodyDoc sameLine sep body)

sepBodyDoc : Bool -> String -> Expr -> Doc
sepBodyDoc sameLine sep body
  | isGuardsBody body = printExprBody body
  | isBareBlock body = Cat (text sep) (printExprBody body)
  | isKeywordBlock body && not (commentAbove body) =
    -- `= match scrut` / `= do` stays on the head's line when that line
    -- fits; otherwise the whole block moves below the separator, so a wide
    -- head breaks at `=` before anything inside the scrutinee does.
    let b = printExprBody body
    if sameLine then
      Cat (text (sep ++ " ")) b
    else
      Alt (Cat (text (sep ++ " ")) b) (Cat (text sep) (Nest 2 (Cat Hardline b)))
  | otherwise =
    let s = (exprSpan body).startLine
    let leading = if s > 0 then popBefore s else []
    if isNonEmptyL leading then
      Cat
        (text sep)
        (Nest
          2
          (Cat
            Hardline
            (Cat
              (leadingCommentsDoc leading s)
              (soloDoc body (_ => printExprBody body)))))
    else if isDelimitedBody body || appHugsLast body then
      Hang sep (soloDoc body (_ => printExprBody body))
    else if sameLine then
      let solo = soloDoc body (_ => printExprBody body)
      let flat = flatDoc solo
      if docHasHardline flat then
        Cat (text sep) (group (nest (Cat Line solo)))
      else
        Cat (text (sep ++ " ")) flat
    else
      Cat
        (text sep)
        (group (nest (Cat Line (soloDoc body (_ => printExprBody body)))))

-- Is a comment pending above the first line of `e`?
commentAbove : Expr -> Bool
commentAbove e =
  let s = (exprSpan e).startLine
  not !noClaimRef && s > 0 && pendingWithin 0 (s - 1)

-- An expression in body/statement position (the same doc `printExpr` builds;
-- kept as its own name for the call sites that read as "the body").
printExprBody : Expr -> Doc
printExprBody e = printExpr precTop e

-- ── Blocks ────────────────────────────────────────

stmtPiece : DoStmt -> Piece
stmtPiece st = match stmtSpan st
  Span s sc en ec => match unitStartAt 1 s sc
    (s2, sc2) => Piece s2 sc2 en ec (_ => printDoStmt st)

printBlock : List DoStmt -> Doc
printBlock stmts = printBlockPieces (map stmtPiece stmts)

printBlockPieces : List Piece -> Doc
printBlockPieces pieces = indentBlock (joinHard (pieceDocsHard pieces))

-- A `let … in` chain whose innermost body is a block, as the pieces of one
-- block with each binding a `let` statement: the parser opens a block after
-- `=` or `=>`, never after `in`, so `let … in` followed by a block on the next
-- lines does not read back.  Desugar makes this shape from a `where` over a
-- block body.
letBlockPieces : Expr -> Option (List Piece)
letBlockPieces (ELoc _ e) = letBlockPieces e
letBlockPieces (EBlock stmts) = Some (map stmtPiece stmts)
letBlockPieces (ELet site isf pat rhs body) =
  map (stmtPiece (DoLet False isf pat rhs site) :: _) (letBlockPieces body)
letBlockPieces (ELetGroup binds body) = do
  heads <- letRecPieces binds
  rest <- letBlockPieces body
  pure (heads ++ rest)
-- Any other node ends the chain on a body that is not a block.
-- lint-disable-next-line rule-walker-wildcard
letBlockPieces _ = None

-- One `let` statement per binding (`groupLetKeyword`); a binding of several
-- clauses has no one-statement spelling, so the group stays `let rec … in`.
letRecPieces : List LetBind -> Option (List Piece)
letRecPieces [] = Some []
letRecPieces ((LetBind name [FunClause pats rhs] _ _) :: rest) =
  map (letRecPiece name pats rhs :: _) (letRecPieces rest)
letRecPieces _ = None

letRecPiece : String -> List Pat -> Expr -> Piece
letRecPiece name pats rhs = match exprSpan rhs
  Span s sc en ec => Piece s sc en ec (_ =>
    Cat
      (groupLetKeyword pats rhs)
      (Cat
        (text name)
        (Cat
          (concatD (map (p => Cat (text " ") (printPatAtom p)) pats))
          (sepBody " =" rhs))))

-- The keyword that spells a group's binding as a `let` of its own: `let rec`
-- takes functions only, so a value binding is a plain `let`.
groupLetKeyword : List Pat -> Expr -> Doc
groupLetKeyword pats rhs = match (pats, unwrapLams rhs)
  ([], ([], _)) => text "let "
  _ => text "let rec "

printDoStmt : DoStmt -> Doc
printDoStmt (DoBind pat e) =
  Cat (printPatNoBareOr pat) (Cat (text " <- ") (printExprBody e))
printDoStmt (DoExpr e) = printExprBody e
printDoStmt (DoLet isMut False pat e _) =
  Cat
    (text "let ")
    (Cat (if isMut then text "mut " else Nil) (letBindingDoc pat e))
printDoStmt (DoLet isMut True pat e _) = printDoLetRec isMut pat e
printDoStmt (DoAssign x e) = Cat (text x) (sepBody " =" e)

-- The `let`-binder pattern position is special: `letKind` (parser.mdk) reads
-- a leading bare identifier as the start of a plain/function-shaped binder
-- before it ever tries full pattern syntax, so a pattern shape that itself
-- starts with a bare identifier — an as-pattern (`p@(...)`) or a cons
-- pattern (`x :: xs`) — must be parenthesized here to force the parser back
-- onto the general-pattern path. Every other pattern shape already
-- self-delimits (`(a, b)`, `[a, b]`, a parenthesized `PCon`, `Rec { … }`) or
-- is the plain identifier the fast path is written for (`PVar`) (#2908).
printLetBinderPat : Pat -> Doc
printLetBinderPat pat =
  if letBinderNeedsParens pat then
    Cat (text "(") (Cat (printPat pat) (text ")"))
  else
    printPat pat

letBinderNeedsParens : Pat -> Bool
letBinderNeedsParens (PAs _ _ _ _) = True
letBinderNeedsParens (PCons _ _) = True
letBinderNeedsParens (POr _) = True
-- `let b'x' = e` reads as a name spelled `b'x'`.
letBinderNeedsParens (PLit (LByte _)) = True
letBinderNeedsParens (PRng (LByte _) _ _) = True
letBinderNeedsParens (PLoc _ p) = letBinderNeedsParens p
letBinderNeedsParens _ = False

-- A recursive block `let`: either a curried function form (`let f a b = …`,
-- always self-recursive with no keyword needed) or an explicit `let rec name
-- = …` wrapping an already-written lambda. Losing this distinction and
-- always printing the plain `let pat = rhs` form drops the recursion the
-- source asked for (#2932).
printDoLetRec : Bool -> Pat -> Expr -> Doc
printDoLetRec isMut (PVar f _ _) rhs = match unwrapLams rhs
  ([], body) =>
    Cat
      (text "let rec ")
      (Cat
        (if isMut then text "mut " else Nil)
        (Cat (text f) (sepBody " =" body)))
  (args, body) =>
    Cat
      (text "let ")
      (Cat
        (if isMut then text "mut " else Nil)
        (Cat
          (Cat
            (text f)
            (concatD (map (p => Cat (text " ") (printPatAtom p)) args)))
          (sepBody " =" body)))
printDoLetRec isMut pat rhs =
  Cat
    (text "let rec ")
    (Cat
      (if isMut then text "mut " else Nil)
      (Cat (printLetBinderPat pat) (sepBody " =" rhs)))

-- ── let … in ──────────────────────────────────────

-- `let [f args] = rhs in body`: one line when it fits, else the body drops one
-- step below the line-final `in`.
printELet : Bool -> Pat -> Expr -> Expr -> Doc
printELet True (PVar f _ _) rhs e2 = match unwrapLams rhs
  -- `let rec` of a value is an error, which a plain `let` would hide.
  ([], _) => letInDoc (text "let rec \{f}") rhs e2
  (args, body) =>
    let headD =
      Cat
        (text "let ")
        (Cat
          (text f)
          (concatD (map (p => Cat (text " ") (printPatAtom p)) args)))
    letInDoc headD body e2
printELet _ pat e1 e2 = match letAnnotRhs pat e1
  Some (ty, inner) =>
    letInDoc
      (Cat (text "let ") (Cat (printLetBinderPat pat) (annotSuffixDoc ty)))
      inner
      e2
  None => letInDoc (Cat (text "let ") (printLetBinderPat pat)) e1 e2

-- `let x : T = e` parses to `EAnnot e T` on the rhs (parser.mdk, letIdentBody).
-- Printed as `e : T` the annotation lands on the rhs's last piece (a lambda
-- body), so the binder form is the one that keeps it covering the whole rhs.
letAnnotRhs : Pat -> Expr -> Option (Ty, Expr)
letAnnotRhs (PVar _ _ _) e = match stripLocE e
  EAnnot inner ty => Some (ty, inner)
  _ => None
letAnnotRhs _ _ = None

letBindingDoc : Pat -> Expr -> Doc
letBindingDoc pat e = match letAnnotRhs pat e
  Some (ty, inner) =>
    Cat (printLetBinderPat pat) (Cat (annotSuffixDoc ty) (sepBody " =" inner))
  None => Cat (printLetBinderPat pat) (sepBody " =" e)

annotSuffixDoc : Ty -> Doc
annotSuffixDoc ty = Cat (text " : ") (printType ty)

letInDoc : Doc -> Expr -> Expr -> Doc
letInDoc headD rhs e2 =
  let rhsD = closedBefore rhs (noClaimDoc (_ => printExprBody rhs))
  let bodyD = soloDoc e2 (_ => printExprBody e2)
  group
    (Cat
      headD
      (Cat (text " = ") (Cat rhsD (Cat (text " in") (nest (Cat Line bodyD))))))

-- An expression that more text follows on its last line (the `in` of a `let`,
-- the `then` of a condition, the `..` of a range), bracketed when it breaks
-- over lines and that last line sits inside a block it opens: the text would
-- otherwise join the block.  A block form always breaks (`endsInLayoutBlock`);
-- an `if` or a lambda does when it is too wide for its line
-- (`endsIndentedWhenBroken`).
closedBefore : Expr -> Doc -> Doc
closedBefore e d
  | docHasHardline d && endsInLayoutBlock e = Cat (text "(") (Cat d (text ")"))
  | endsIndentedWhenBroken e = bracketedWhenBroken d
  | otherwise = d

-- Whether an expression that breaks to fit its line ends inside a block it
-- opens: a branch after `else`, or a body below its `=>` or `:=`.  Follows the
-- same last forms as `endsInLayoutBlock`.
endsIndentedWhenBroken : Expr -> Bool
endsIndentedWhenBroken e = match stripLocE e
  EIf _ _ _ => True
  ELam _ body => not (isDelimitedBody body)
  ELet _ _ _ _ body => endsIndentedWhenBroken body
  ELetGroup _ body => endsIndentedWhenBroken body
  EAnnot body _ => endsIndentedWhenBroken body
  EHeadAnnot body _ => endsIndentedWhenBroken body
  EBinOp ":=" _ r _ => not (isDelimitedBody r)
  -- Every other form ends on an operand or a closing bracket.
  -- lint-disable-next-line rule-walker-wildcard
  _ => False

-- The parameters of a `let`-bound function and its body.  `let f a b = e` holds
-- one lambda a parameter, so a lambda of several (`a b => e`) is part of the body.
unwrapLams : Expr -> (List Pat, Expr)
unwrapLams e = match stripLocE e
  ELam [pat] body =>
    let (pats, inner) = unwrapLams body
    (pat :: pats, inner)
  _ => ([], e)

-- Expression-position `let rec f args = rhs in body` (one binding).  A group
-- with several bindings cannot be spelled in expression position; it prints as
-- nested `let … in` forms.
letRecInDoc : List LetBind -> Expr -> Doc
letRecInDoc binds body = go binds
  where
    go [] = printExprBody body
    go ((LetBind name clauses _ _) :: rest) =
      let inner = go rest
      match clauses
        [FunClause pats rhs] =>
          let headD =
            Cat
              (groupLetKeyword pats rhs)
              (Cat
                (text name)
                (concatD (map (p => Cat (text " ") (printPatAtom p)) pats)))
          let rhsD =
            closedBefore
              rhs
              (withBound (exprSpan body).startLine (_ => printExprBody rhs))
          group
            (Cat
              headD
              (Cat
                (text " = ")
                (Cat rhsD (Cat (text " in") (nest (Cat Line inner))))))
        _ => inner

-- ── if / then / else ──────────────────────────────

-- `if c then t else e`: one line when it fits; else `then`/`else` on their
-- own lines with the branches one step below; an `if` in else position
-- ladders as `else if`.  Block branches (`then do`, `else match`) always break.
printIf : Expr -> Expr -> Expr -> Doc
printIf c t els = group (ifLadder c t els)

ifLadder : Expr -> Expr -> Expr -> Doc
ifLadder c t els =
  let condD = noClaimDoc (_ => condExprDoc c)
  let mkBranch =
    _ => ifBranchOf "then" t (if isUnitLit els then
      printExprBody
    else
      beforeElseDoc)
  let thenD = withBound (exprSpan els).startLine mkBranch
  let elseD = ifElsePart els
  Cat (text "if ") (Cat condD (Cat (text " ") (Cat thenD elseD)))

-- `if let p = e then t else f`.  Its branches are expressions, never blocks, so
-- the broken form is read only between brackets, where a line break is free.
ifLetDoc : (Pat, Expr, Expr, Expr) -> Doc
ifLetDoc (p, sc, t, els) =
  let scD = noClaimDoc (_ => condExprDoc sc)
  -- Between brackets no line break ends the branch either.
  let mkBranch =
    _ => ifBranchOf "then" t (if danglesElse t then parenDoc else printExprBody)
  let thenD = withBound (exprSpan els).startLine mkBranch
  Cat
    (text "if let ")
    (Cat
      (printPatListElem p)
      (Cat
        (text " = ")
        (Cat
          scD
          (Cat (text " ") (Cat thenD (Cat Line (ifBranch "else" els)))))))

ifElsePart : Expr -> Doc
ifElsePart els
  | isUnitLit els = Nil
  | otherwise = match stripLocE els
    EIf c2 t2 e2 => Cat Line (Cat (text "else ") (ifLadder c2 t2 e2))
    _ => Cat Line (ifBranch "else" els)

-- `kw` + its branch: a `do`/`match` keeps its keyword adjacent; a bare block
-- indents under the keyword; anything else hangs one step below when broken.
ifBranch : String -> Expr -> Doc
ifBranch kw b = ifBranchOf kw b printExprBody

ifBranchOf : String -> Expr -> (Expr -> Doc) -> Doc
ifBranchOf kw b print = bracketed False (_ => ifBranchDoc kw b print)

ifBranchDoc : String -> Expr -> (Expr -> Doc) -> Doc
ifBranchDoc kw b print
  | isBareBlock b = Cat (text kw) (printExprBody b)
  | isKeywordBlock b && not (commentAbove b) =
    Cat (text kw) (Cat (text " ") (printExprBody b))
  | otherwise = Cat (text kw) (nest (Cat Line (soloDoc b (_ => print b))))

-- A `then` branch with an `else` after it.  On one line that `else` belongs to the
-- nearest `if`, so a branch that ends in an `if` without one is parenthesized;
-- broken, the branch's own indentation ends it.
beforeElseDoc : Expr -> Doc
beforeElseDoc b =
  let d = printExprBody b
  if danglesElse b then
    Cat (FlatAlt Nil (text "(")) (Cat d (FlatAlt Nil (text ")")))
  else
    d

-- Would an `else` written after the expression belong to an `if` inside it?
danglesElse : Expr -> Bool
danglesElse e = match stripLocE e
  EIf _ _ els => isUnitLit els || danglesElse els
  ELam _ body => danglesElse body
  ELet _ _ _ _ body => danglesElse body
  ELetGroup _ body => danglesElse body
  EBinOp ":=" _ r _ => danglesElse r
  -- Every other form ends on an operand, a block or a closing bracket.
  -- lint-disable-next-line rule-walker-wildcard
  _ => False

-- ── match ─────────────────────────────────────────

printMatch : Expr -> List Arm -> Doc
printMatch sc arms =
  let (Span s _ en _) = exprSpan sc
  let mk = _ => matchScrutineeDoc sc
  let scD =
    if isDelimitedBody sc then
      withinBrackets en mk
    else
      noClaimDoc (_ => withBound s mk)
  Cat (text "match ") (Cat scD (printMatchArms arms))

-- A scrutinee wraps only INSIDE brackets: the lexer reads a deeper line after a
-- bare `match …` header as the arms block.  An atom (already bracketed) prints
-- normally; anything else prints flat when that fits the line, else
-- parenthesized so it may break inside.  An application that hugs a literal
-- which breaks one element per line breaks inside that literal's own brackets
-- instead, and needs no parentheses.  The broken literal ends with a comma,
-- which the next run reads as a forced break, so both runs must reach the one
-- layout: flat on the separator's line, flat one step below it, or hugged on
-- the separator's line (`AltBelow`).
-- A bracketed literal keeps the comments between its brackets (`printMatch`).  Any
-- other scrutinee is printed with no comment in reach: one inside it moves to the
-- first arm, where the next run finds it, and one of an arm is not its own.
matchScrutineeDoc : Expr -> Doc
matchScrutineeDoc sc =
  let d = printExpr precTop sc
  let wrapped = Cat (text "(") (Cat d (text ")"))
  if exprPrec sc >= precAtom then
    d
  else if docHasHardline d then
    -- a forced break (a magic-comma literal, a preserved blank line) must
    -- not be flattened into text; a hugged last argument keeps its opener
    -- on the `match` line and breaks inside its own brackets.  A hugged
    -- application whose hug form overflows explodes one argument per line,
    -- which needs the parentheses.
    if appHugsLast sc then
      Alt d wrapped
    else if isDelimitedBody sc then
      d
    else
      wrapped
  else
    let flat = renderFlat d
    if hugsPerLineLiteral sc then
      AltBelow
        (stringLength "match " + stringLength flat)
        (text flat)
        (Alt d wrapped)
    else
      Alt (text flat) wrapped

-- Does the application hug a literal that breaks one element per line and is read
-- back as forced?  Its broken form ends with a comma the next run pins.  A packed
-- list, a lambda and a one-element list or array read the same on the next run.
hugsPerLineLiteral : Expr -> Bool
hugsPerLineLiteral e =
  appHugsLast e
    && (match collectApp [] e
      (_, args) => any breaksPerLine (last args))

breaksPerLine : Expr -> Bool
breaksPerLine e = match stripLocE e
  EListLit es => severalPerLine es
  EArrayLit es => severalPerLine es
  ETuple es => several es
  ERecordCreate _ _ fs => isNonEmptyL fs
  ERecordUpdate _ fs _ => isNonEmptyL fs
  EVariantUpdate _ _ _ fs => isNonEmptyL fs
  EMapLit _ kvs => isNonEmptyL kvs
  ESetLit _ es => isNonEmptyL es
  _ => False

severalPerLine : List Expr -> Bool
severalPerLine es = several es && not (isFillable es)

several : List a -> Bool
several (_ :: _ :: _) = True
several _ = False

-- Does the document contain a break that no layout can remove?
docHasHardline : Doc -> Bool
docHasHardline Hardline = True
docHasHardline BlankLine = True
docHasHardline (LineComment _) = True
docHasHardline (Cat a b) = docHasHardline a || docHasHardline b
docHasHardline (Nest _ d) = docHasHardline d
docHasHardline (Group d) = docHasHardline d
docHasHardline (FlatAlt _ b) = docHasHardline b
docHasHardline (Alt a _) = docHasHardline a
docHasHardline (Whole d) = docHasHardline d
docHasHardline (AltBelow _ a _) = docHasHardline a
docHasHardline (Hang _ d) = docHasHardline d
docHasHardline (Fill _ ds) = any docHasHardline ds
docHasHardline (Nil | Text _ | Line | Softline) = False

-- An arm's start is its pattern's position, which a bare constructor pattern
-- (`None =>`) does not carry — the parser records every arm's start position
-- (the parser's arm-start table), and the latest recorded start at or before the arm's first
-- located token is the arm's own.
armPiece : Arm -> Piece
armPiece arm = match armSpan arm
  Span s sc en ec => match unitStartAt 0 s sc
    (s2, sc2) => Piece s2 sc2 en ec (_ => matchArmDoc arm)

-- A unit's start is its first token, which the AST does not always carry (a
-- bare constructor pattern `None =>`, a `let` keyword, a method name) — the
-- parser records the start position of every arm, statement, method and
-- where-clause (`setUnitStarts`, tagged by kind: 0 arm, 1 statement, 2 impl
-- method, 3 where-clause, 4 record field, 5 the `where` keyword of a
-- declaration, 6 the last token of an interface member's signature), and the latest recorded start of that kind at or before a
-- unit's first located token is the unit's own.
-- Sorted by (kind, line, col) so each unit's lookup is a binary search; a
-- scan per unit made a file with N units cost N^2, in `fmt` and in every
-- `declToString` call lint makes after a parse.
unitStartsRef : Ref (Array (Int, Int, Int))
unitStartsRef = Ref (arrayFromList [])

export
setUnitStarts : List (Int, Int, Int) -> Unit
setUnitStarts ps = unitStartsRef := arrayFromList (sortBy cmpUnit ps)

cmpUnit : (Int, Int, Int) -> (Int, Int, Int) -> Ordering
cmpUnit (k1, l1, c1) (k2, l2, c2) =
  if k1 /= k2 then compare k1 k2 else cmpPos (l1, c1) (l2, c2)

-- number of entries at or before (kind, line, col)
unitUpperBound : Array (Int, Int, Int) -> (Int, Int, Int) -> Int
unitUpperBound arr (kind, line, col) =
  partitionPoint
    ((k, l, c) => k < kind || k == kind && (l < line || l == line && c <= col))
    arr

-- the latest recorded unit start of `kind` at or before (line, col); (line,
-- col) itself when none is recorded (or the unit carries no location at all)
unitStartAt : Int -> Int -> Int -> (Int, Int)
unitStartAt kind line col =
  if line == 0 then
    (0, 0)
  else
    let arr = !unitStartsRef
    let i = unitUpperBound arr (kind, line, col)
    if i == 0 then
      (line, col)
    else match arr[i - 1]
      (k, l, c) => if k == kind then (l, c) else (line, col)

-- the first recorded position of `kind` at or after (line, col), and (line, col)
-- itself when there is none
unitEndAfter : Int -> Int -> Int -> (Int, Int)
unitEndAfter kind line col =
  let arr = !unitStartsRef
  let i = unitUpperBound arr (kind, line, col - 1)
  if i >= arrayLength arr then
    (line, col)
  else match arr[i]
    (k, l, c) => if k == kind then (l, c) else (line, col)

printMatchArms : List Arm -> Doc
printMatchArms arms = indentBlock (joinHard (pieceDocsHard (map armPiece arms)))

matchArmDoc : Arm -> Doc
matchArmDoc (Arm pat guards body) =
  let guardsD = noClaimDoc (_ => matchGuardsDoc guards)
  Cat (printPatArm pat) (Cat guardsD (armBodyDoc body))

-- An arm body that carries a `where` (an `ELetGroup`).  The body is its own unit:
-- a comment on the body's line belongs to the body, not to the bindings after
-- it, whose lines the group's span covers.
--
-- `where` follows the body on its last line, bindings indented under it.  The
-- body's trailing comment moves to that `where` line, since any text after the
-- body's own line would sit inside the comment.  No `let … in` form reads back
-- as the group: `let rec` takes functions only, and nested `let`s scope each
-- binding over only the ones after it.
armBodyDoc : Expr -> Doc
armBodyDoc body = match stripLocE body
  ELetGroup binds inner => whereArmDoc binds inner
  _ => sepBody " =>" body

-- The body is printed once, without claiming its comments.  A body that breaks
-- over lines (a magic-comma list) keeps its own layout, and `where` follows its
-- last line; any other body is forced flat onto the arm line.  A broken body
-- whose last line sits inside a block it opens (`endsInLayoutBlock`) is
-- parenthesized: `where` on that line would join the inner block's last arm or
-- statement instead of the arm.
whereArmDoc : List LetBind -> Expr -> Doc
whereArmDoc binds inner =
  let bodyD = noClaimDoc (_ => printExprBody inner)
  match exprSpan inner
    Span _ _ en ec =>
      let trailDoc =
        concatD (map (c => LineComment (pcText c)) (popTrailingAt en ec))
      let headD =
        if not (docHasHardline bodyD) then
          text (" => " ++ renderFlat bodyD)
        else if endsInLayoutBlock inner then
          Cat (text " => (") (Cat bodyD (text ")"))
        else
          Cat (text " => ") bodyD
      Cat
        headD
        (Cat (text " where") (Cat trailDoc (Nest 2 (letGroupClauses binds))))

-- Does the expression's printed last line belong to a layout block it opens (a
-- `match` arm, a `do` or block statement)?  Follows the form that prints last
-- without brackets of its own: a lambda's body, an `if`'s final branch, a
-- `let … in` body, the annotated expression, the right side of `:=`.
endsInLayoutBlock : Expr -> Bool
endsInLayoutBlock e = match stripLocE e
  EMatch _ _ => isNone (ifLetParts e)
  EDo _ _ => True
  EBlock _ => True
  EGuards _ => True
  ELam _ body => endsInLayoutBlock body
  EIf _ t els =>
    if isUnitLit els then endsInLayoutBlock t else endsInLayoutBlock els
  ELet _ _ _ _ body => endsInLayoutBlock body
  ELetGroup _ body => endsInLayoutBlock body
  EAnnot body _ => endsInLayoutBlock body
  EHeadAnnot body _ => endsInLayoutBlock body
  EBinOp ":=" _ r _ => endsInLayoutBlock r
  ELit _ | EVar _ | EApp _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EStringInterp _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ELoc _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EBinOp _ _ _ _ =>
    False

matchGuardsDoc : List Guard -> Doc
matchGuardsDoc [] = Nil
matchGuardsDoc guards =
  Cat (text " if ") (sepBy (text ", ") (map guardDoc guards))

-- The parser reads a guard's expression at the pipe level, so an assignment, a
-- lambda or an annotation keeps its parentheses.
guardDoc : Guard -> Doc
guardDoc (GBool g) = printExpr precPipe g
guardDoc (GBind gp g) =
  Cat (printPatNoBareOr gp) (Cat (text " <- ") (printExpr precPipe g))

-- A condition (`if c then`) is followed by more text on its last line,
-- so a form that carries its own trailing text (`match` arms, `if … then`,
-- `let … in`, a `: ty` annotation) keeps its parentheses: it would otherwise
-- swallow what follows.
condExprDoc : Expr -> Doc
condExprDoc c = match stripLocE c
  EMatch _ _ => parenDoc c
  EIf _ _ _ => parenDoc c
  ELet _ _ _ _ _ => parenDoc c
  ELetGroup _ _ => parenDoc c
  EAnnot _ _ => parenDoc c
  EDo _ _ => parenDoc c
  ELam _ _ => parenDoc c
  _ => closedBefore c (printExpr precTop c)

-- Function/where guard arms: indented block of `| guards = body`.
guardArmPiece : GuardArm -> Piece
guardArmPiece arm = match guardArmSpan arm
  Span s sc en ec => Piece s sc en ec (_ => guardArmDoc arm)

printGuardArms : List GuardArm -> Doc
printGuardArms arms =
  indentBlock (joinHard (pieceDocsHard (map guardArmPiece arms)))

guardArmDoc : GuardArm -> Doc
guardArmDoc (GuardArm guards body) =
  let hd =
    noClaimDoc (_ => Cat (text "| ") (sepBy (text ", ") (map guardDoc guards)))
  Cat hd (sepBody " =" body)

-- ── Binary operators ──────────────────────────────

-- Every binary operator is spaced.  A chain of operators at one precedence
-- level is one group: `a op b op c` flat, else one operand per line with the
-- operator LEADING.  Tighter-binding sub-chains are their own groups.
printBinOp : Expr -> Doc
printBinOp e =
  let op = topOp e
  let prec = binopPrec op
  if op == ":=" then match stripLocE e
    EBinOp _ l r _ => Cat (printExpr (precAssign + 1) l) (sepBody " :=" r)
    _ => Nil
  else
    -- A same-level operand is parenthesized on the side the operator does not
    -- associate to; the collected spine never holds one on the other side.

    let ra = isRightAssoc op
    let headPrec = if ra then prec + 1 else prec
    let rightPrec = prec + 1
    match collectChain prec [] e
      (head, rights) =>
        let headPiece = match exprSpan head
          Span s sc en ec => Piece s sc en ec (_ => printOperand headPrec head)
        let ps = headPiece :: map (r => rightPiece rightPrec r) rights
        let outs = pieceDocs noSep ps
        group (nest (joinLine outs))

topOp : Expr -> String
topOp e = match stripLocE e
  EBinOp op _ _ _ => op
  _ => ""

rightPiece : Int -> (String, Expr) -> Piece
rightPiece rightPrec (o, r) = match exprSpan r
  Span s sc en ec => Piece s sc en ec (_ =>
    Cat (text o) (Cat (text " ") (printOperand rightPrec r)))

-- An operand of a chain: its own precedence-correct doc; an application or a
-- lambda breaks inside itself.
printOperand : Int -> Expr -> Doc
printOperand prec e = printExpr prec e

-- Flatten the same-precedence spine into (head, [(op, right)]).  A
-- left-associative operator collects down its LEFT spine; the right-associative
-- `::` collects down its RIGHT spine.  A parenthesized sub-chain (an `ELoc`
-- atom) at the same level flattens in — the parse is the same either way.
collectChain : Int -> List (String, Expr) -> Expr -> (Expr, List (String, Expr))
collectChain prec acc (ELoc l e) = match stripLocE e
  EBinOp op _ _ _ =>
    if binopPrec op == prec then collectChain prec acc e else (ELoc l e, acc)
  _ => (ELoc l e, acc)
collectChain prec acc (EBinOp op l r rf)
  | binopPrec op /= prec = (EBinOp op l r rf, acc)
  | isRightAssoc op = (l, rightSpine prec op r)
  | otherwise = collectChain prec ((op, r) :: acc) l
collectChain _ acc head = (head, acc)

-- The operands of a right-associative spine after its head, each paired with
-- the operator that precedes it: `a :: (b :: c)` → [(::, b), (::, c)].
rightSpine : Int -> String -> Expr -> List (String, Expr)
rightSpine prec opBefore e = match stripLocE e
  EBinOp op l2 r2 _ =>
    if binopPrec op == prec && isRightAssoc op then
      (opBefore, l2) :: rightSpine prec op r2
    else
      [(opBefore, e)]
  _ => [(opBefore, e)]

-- ── Application ───────────────────────────────────

-- `head arg … arg`: one line when it fits; else, when the last argument is
-- self-indenting (a lambda, a block, a literal) and the others fit whole ahead of
-- it, hug it — `head a (x =>` and break inside; else one argument per line, one
-- step in.
printAppSpine : Expr -> Doc
printAppSpine e = match collectApp [] e
  (head, []) => printExpr precApp head
  (head, args) =>
    -- A prefix-operator head keeps its parens: `!fr 41` reads as `!(fr 41)`.
    let headD = printExpr precPostfix head
    let ps = argPiecesIndexed head args
    if appHugsLast e && not (anyCommented ps) then
      let initOuts = pieceDocs noSep (argPiecesIndexed head (initList args))
      let initDocs = map pieceOutDoc initOuts
      match last args
        Some lastArg => match lastArgDocs head (argBefore head args) lastArg
          (openD, closedD) =>
            let explode =
              group
                (Nest
                  2
                  (Cat headD (argLines head args (initDocs ++ [closedD]))))
            let hug =
              Cat
                headD
                (Cat
                  (concatD (map (d => Cat (text " ") (Whole d)) initDocs))
                  (Cat (text " ") openD))
            group (Alt hug explode)
        None => headD
    else
      let outs = pieceDocs noSep ps
      group (Nest 2 (Cat headD (argLines head args (map pieceOutDoc outs))))

-- The arguments, each on a line of its own when the application breaks.  A line
-- outside brackets cannot start with a tight `-1`, which stays on the line of what it
-- follows.
argLines : Expr -> List Expr -> List Doc -> Doc
argLines head args docs = concatD (zipWith argLine args docs)
  where
    freeLines = !bracketedRef
    tight arg =
      not freeLines
        && isTightNegLitArg arg
        && not (headIsNumericHead (stripLocE head))
    argLine arg d = Cat (if tight arg then text " " else Line) d

-- What the spine prints just ahead of its last argument.
argBefore : Expr -> List Expr -> Expr
argBefore head args = optionOr head (last (initList args))

-- The last argument of a hugging application, as (open, closed): the open
-- form renders broken (`(x =>` with the body below, `[` with the elements
-- below); the closed form is the ordinary one-line-when-it-fits doc.  Both
-- share one body doc, so comments inside it are placed exactly once.
-- `before` is what the spine prints just ahead of this argument: the argument
-- before it, or the head when it is the sole argument (`appArgDoc`).
lastArgDocs : Expr -> Expr -> Expr -> (Doc, Doc)
lastArgDocs head before arg = match stripLocE arg
  ELam pats body =>
    let patsD = lamParamsDoc pats
    let bodyPart = sepBody " =>" body
    let openD = Cat (text "(") (Cat patsD (Cat (openBody bodyPart) (text ")")))
    let closedD = Cat (text "(") (Cat patsD (Cat bodyPart (text ")")))
    (openD, closedD)

  _ =>
    let d = appArgDoc head before arg
    (openDoc d, d)

-- A separator+body doc with its width group removed, so the body always
-- drops below the separator.
openBody : Doc -> Doc
openBody (Cat s (Group g)) = Cat s g
openBody (Hang sep d) = hangInline sep d
openBody d = d

-- A doc with its outermost width group removed (through one layer of parens).
openDoc : Doc -> Doc
openDoc (Group d) = d
openDoc (Cat (Text "(") (Cat (Group d) (Text ")"))) =
  Cat (text "(") (Cat d (text ")"))
openDoc (Cat (Text "(") (Cat d (Text ")"))) = Cat (text "(") (Cat d (text ")"))
openDoc d = d

argPieceAt : Expr -> Expr -> Expr -> Piece
argPieceAt head before arg = match exprSpan arg
  Span s sc en ec => Piece s sc en ec (_ => appArgDoc head before arg)

-- Piece a whole argument list, each argument with what the spine prints just
-- ahead of it: the head for the first, the argument before it for the rest.
argPiecesIndexed : Expr -> List Expr -> List Piece
argPiecesIndexed head args = go head args
  where
    go _ [] = []
    go before (a :: rest) = argPieceAt head before a :: go a rest

-- An application argument: atom-parenthesized by precedence, EXCEPT a tight
-- negative literal (`f -1`) under a non-numeric head and a Ref deref (`f !r`),
-- which the parser reads as arguments in their own right and which must print
-- bare to round-trip to the same node.  A record update that follows a bare
-- constructor, the head or the argument `before` it, is force-parenthesized
-- regardless of its own precedence: `Con { … }` reparses as a brace attached
-- to `Con` itself (`upperBrace`, parser.mdk), not as a record-shaped argument
-- after `Con` (#2909).
appArgDoc : Expr -> Expr -> Expr -> Doc
appArgDoc head before x =
  if ctorArgNeedsParens before x then
    Cat (text "(") (Cat (printExpr precTop x) (text ")"))
  else if isTightNegLitArg x && not (headIsNumericHead (stripLocE head)) then
    printExprRaw None (stripLocE x)
  else if isTightDerefArg x then
    printExprRaw None (stripLocE x)
  else
    printExpr precPostfix x

ctorArgNeedsParens : Expr -> Expr -> Bool
ctorArgNeedsParens before arg = isBareCtorHead before && isBraceGlueArg arg

isBareCtorHead : Expr -> Bool
isBareCtorHead e = match stripLocE e
  EVar c => isCtorLikeName c
  _ => False

isCtorLikeName : String -> Bool
isCtorLikeName s =
  let cs = stringToChars s
  arrayLength cs > 0 && isUpper (arrayGetUnsafe 0 cs)

-- Only an UNTAGGED record update (`{ base | f = v }`) prints with a leading
-- `{` of its own — a record create or variant update always prints with its
-- own tag identifier first (`Con { … }`), so nesting one under an outer
-- constructor's first-argument slot never risks fusing with that outer
-- head's token.
isBraceGlueArg : Expr -> Bool
isBraceGlueArg e = match stripLocE e
  ERecordUpdate _ _ _ => True
  _ => False

isTightDerefArg : Expr -> Bool
isTightDerefArg e = match stripLocE e
  EUnOp "!" _ _ => True
  _ => False

isTightNegLitArg : Expr -> Bool
isTightNegLitArg e = match stripLocE e
  ELit l => isNegLit l
  ENumLit n _ _ => n < 0
  _ => False

headIsNumericHead : Expr -> Bool
headIsNumericHead (ENumLit _ _ _) = True
headIsNumericHead (EWideLit _ _ _ _) = True
headIsNumericHead (ELit (LInt _)) = True
headIsNumericHead (ELit (LFloat _)) = True
headIsNumericHead (ELit (LU64 _ _)) = True
headIsNumericHead (ELit (LI64 _ _)) = True
headIsNumericHead _ = False

collectApp : List Expr -> Expr -> (Expr, List Expr)
collectApp acc (EApp f x) = collectApp (x :: acc) f
collectApp acc (ELoc l e) = match stripLocE e
  EApp f x => collectApp acc (EApp f x)
  _ => (ELoc l e, acc)
collectApp acc head = (head, acc)

-- ── Declarations ──────────────────────────────────

-- The RHS of `<header> = <body>`.
printDefRhs : Expr -> Doc
printDefRhs body = match stripLocE body
  EGuards arms => printGuardArms arms
  ELetGroup binds inner => printWhere binds inner
  _ => sepBody " =" body

-- `body` + an indented `where` block (decl-body position only). The body's
-- comments stop at the `where` line: a comment after it belongs to the block,
-- and one between the body and `where` stays between them.
printWhere : List LetBind -> Expr -> Doc
printWhere binds inner =
  let whereLine = whereKeywordLine binds inner
  let bodyD = withBound whereLine (_ =>
    if isGuardsBody inner then
      printGuardArms (guardArmsOf inner)
    else
      sepBodyAt True " =" inner)
  let above = if whereLine > 0 then popBefore whereLine else []
  let aboveD = concatD (map (c => Cat Hardline (text (pcText c))) above)
  Cat
    bodyD
    (Nest
      2
      (Cat
        aboveD
        (Cat Hardline (Cat (text "where") (Nest 2 (letGroupClauses binds))))))

-- The line of the `where` keyword that opens [binds], or 0 when the parser
-- recorded none after the body (a tree that was not parsed from this source).
whereKeywordLine : List LetBind -> Expr -> Int
whereKeywordLine ((LetBind _ (clause :: _) _ _) :: _) inner = match (
  clauseSpan clause,
  exprSpan inner,
)
  (Span s sc _ _, Span _ _ bodyEnd _) => match unitStartAt 3 s sc
    (first, firstCol) => match unitStartAt 5 first firstCol
      (line, col) =>
        if first == 0 || line == first && col == firstCol || line < bodyEnd then
          0
        else
          line
whereKeywordLine _ _ = 0

guardArmsOf : Expr -> List GuardArm
guardArmsOf e = match stripLocE e
  EGuards arms => arms
  _ => []

-- The clauses of a `where` block, one per line (comments and blank lines
-- between them preserved).
letGroupClauses : List LetBind -> Doc
letGroupClauses bindings =
  Cat Hardline (joinHard (pieceDocsHard (clausePieces bindings)))

clausePieces : List LetBind -> List Piece
clausePieces [] = []
clausePieces ((LetBind name clauses _ _) :: rest) =
  map (c => clausePiece name c) clauses ++ clausePieces rest

clausePiece : String -> FunClause -> Piece
clausePiece name (FunClause pats rhs) = match clauseSpan (FunClause pats rhs)
  Span s sc en ec => match unitStartAt 3 s sc
    (s2, sc2) =>
      Piece s2 sc2 en ec (_ => Cat (defHeader name pats) (printDefRhs rhs))

printUsePath : UsePath -> Bool -> Doc
printUsePath (UseName names) _ = text (joinWith "." names)
printUsePath (UseGroup names members) forced =
  let pieces = map (m => pieceAt (useMemberLoc m) (_ => useMemberDoc m)) members
  -- The list's closing brace is on the declaration's last line.
  let close = fst !declBoundRef - 1
  let body =
    if forced || anyCommented pieces then
      withinBrackets close (_ => delimitedPieces "{" "}" forced pieces)
    else
      filledDocs "{" "}" (map useMemberDoc members)
  Cat (text (joinWith "." names)) (Cat (text ".") body)
printUsePath (UseWild names) _ = Cat (text (joinWith "." names)) (text ".*")
printUsePath (UseAlias names alias) _ =
  Cat (text (joinWith "." names)) (Cat (text " as ") (text alias))

pieceAt : Loc -> (Unit -> Doc) -> Piece
pieceAt (Loc _ s sc en ec) doc = Piece s sc en ec doc

useMemberDoc : UseMember -> Doc
useMemberDoc (UseMember n allCtors _ alias) =
  let base = if allCtors then Cat (text n) (text "(..)") else text n
  match alias
    Some a => Cat base (text " as \{a}")
    None => base

-- ── data ──────────────────────────────────────────

-- A single `data` variant (without the leading `| `).  A named-field payload
-- is `Name { f : T, g : U }` on one line, else brace-on-name-line with one
-- field per line and a trailing comma:
--   Name {
--     f : T,
--     g : U,
--   }
printVariant : List (String, KindAnn) -> Variant -> Doc
printVariant binders (Variant name (ConPos tys)) =
  Cat
    (text name)
    (Cat
      (bindersDoc binders)
      (concatD (map (t => Cat (text " ") (printTypeAtom t)) tys)))
printVariant binders (Variant name (ConNamed fields nameOmitted)) =
  recordVariantDoc name binders fields nameOmitted []

-- A constructor's existential binders, ` (p : Authority L)` each.
bindersDoc : List (String, KindAnn) -> Doc
bindersDoc [] = Nil
bindersDoc binders = Cat (text " ") (text (ctorBindersSurface binders))

-- The binder list is positional with the variants; a short list reads as
-- "no binders" rather than truncating.
padBindersP : List Variant ->
  List (List (String, KindAnn)) ->
  List (List (String, KindAnn))
padBindersP [] _ = []
padBindersP (_ :: vs) (b :: bs) = b :: padBindersP vs bs
padBindersP (_ :: vs) [] = [] :: padBindersP vs []

-- `Name { … }` with an optional deriving clause that stays on the closing
-- brace's line whether the record fits one line or breaks.
recordVariantDoc : String ->
  List (String, KindAnn) ->
  List Field ->
  Bool ->
  List DeriveRef ->
  Doc
recordVariantDoc name binders fields nameOmitted derives =
  let namePart =
    if nameOmitted then
      text "{"
    else
      Cat (text name) (Cat (bindersDoc binders) (text " {"))
  let sep = Cat (text ",") Line
  group
    (Cat
      namePart
      (Cat
        (nest
          (Cat Line (Cat (sepBy sep (map fieldTyDoc fields)) trailingCommaDoc)))
        (Cat Line (Cat (text "}") (derivesInline derives)))))

fieldTyDoc : Field -> Doc
fieldTyDoc (Field fn ft) = Cat (text fn) (Cat (text " : ") (printType ft))

-- A record type with one constructor, one field to a line:
--   data X = X {
--     f0 : T0,
--     f1 : T1,
--   }
-- Field i is on line i + 1, as in a source written so, by which `medaka fmt` puts
-- each field's trailing comment back.  The deriving clause is on the `}` line, or
-- with `derivesOwnLine` (a comment stands between the brace and `deriving`) on a
-- line of its own.  Any other declaration is printed by `printDecl`.
export
printNamedFieldData : DataVis ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  Bool ->
  Doc
printNamedFieldData vis n params kinds [Variant cname (ConNamed fields nameOmitted)] [binders] derives derivesOwnLine =
  let eqPart =
    if nameOmitted then
      text " = {"
    else
      Cat (text " = ") (Cat (text cname) (Cat (bindersDoc binders) (text " {")))
  let head =
    Cat (text "data ") (Cat (text n) (Cat (tyParamsDoc params kinds) eqPart))
  let body =
    Cat
      (Nest
        2
        (concatD
          (map (f => Cat Hardline (Cat (fieldTyDoc f) (text ","))) fields)))
      (Cat Hardline (text "}"))
  let derivesD =
    if derivesOwnLine && isNonEmptyL derives then
      indentBlock (printDerives derives)
    else
      derivesInline derives
  Cat (visPrefix vis) (Cat head (Cat body derivesD))
printNamedFieldData vis n params kinds variants binders derives _ =
  printDecl (dDataUnresolved vis n params kinds variants binders derives)

tyParamsDoc : List String -> List (Option KindAnn) -> Doc
tyParamsDoc params kinds =
  concatD (map (w => Cat (text " ") (text w)) (tyParamSources params kinds))

printDerives : List DeriveRef -> Doc
printDerives [] = Nil
printDerives derives =
  Cat
    (text "deriving (")
    (Cat (text (joinWith ", " (map deriveRefName derives))) (text ")"))

visPrefix : DataVis -> Doc
visPrefix VisPublic = text "public export "
visPrefix VisAbstract = text "export "
visPrefix VisPrivate = Nil

-- A `data` body.  Flat: `= V1 | V2 | …`.  Broken: a line-final `=`, then one
-- `| Vn` per variant (the first too), and `deriving` on its own line:
--   data Foo =
--     | Bar
--     | Baz
--     deriving (Eq)
-- A single constructor takes no bar, so it sits on its own line after `=`:
--   data Foo =
--     Bar
-- A single record variant breaks inside its braces, and the deriving clause
-- stays on the closing brace's line:
--   data Cfg = Cfg {
--     name : String,
--   } deriving (Eq)
dataBodyDoc : List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  Doc
dataBodyDoc vs0 arg10 derives = go vs0 arg10
  where
    go [] _ = derivesInline derives
    go [Variant name (ConNamed fields nameOmitted)] [[]] =
      Cat (text " = ") (recordVariantDoc name [] fields nameOmitted derives)
    go [v] [b] =
      group
        (Cat
          (text " =")
          (nest
            (Cat (Cat Line (printVariant b v)) (derivesLineOrInline derives))))
    go (v :: vs) (b :: bs) =
      group
        (Cat
          (text " =")
          (nest
            (Cat
              (Cat
                (FlatAlt (Cat Line (text "| ")) (text " "))
                (printVariant b v))
              (Cat
                (concatD
                  (map
                    (vb =>
                      Cat
                        (FlatAlt (Cat Line (text "| ")) (text " | "))
                        (printVariant (snd vb) (fst vb)))
                    (zipL vs bs)))
                (derivesLineOrInline derives)))))
    go vs [] = go vs (padBindersP vs [])

derivesInline : List DeriveRef -> Doc
derivesInline [] = Nil
derivesInline derives = Cat (text " ") (printDerives derives)

-- inside a group: inline when flat, own line when broken
derivesLineOrInline : List DeriveRef -> Doc
derivesLineOrInline [] = Nil
derivesLineOrInline derives = Cat Line (printDerives derives)

-- Render a `data` declaration with interior comments interleaved.
-- `vcomments` is parallel to `variants`: entry i = (leading, trailing) lexemes
-- for variant i.  Any non-empty entry forces one-variant-per-line.
export
printDataDeclCommented : DataVis ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  List (List String, List String) ->
  Doc
printDataDeclCommented vis n params kinds variants binders derives vcomments =
  let head = Cat (text "data ") (Cat (text n) (tyParamsDoc params kinds))
  let variantDocs =
    dataVariantDocsCommented variants (padBindersP variants binders) vcomments
  let deriveDoc =
    if isEmptyL derives then Nil else indentBlock (printDerives derives)
  Cat (visPrefix vis) (Cat head (Cat variantDocs deriveDoc))

commentLinesDoc : List String -> Doc
commentLinesDoc cs = concatD (map (c => Cat Hardline (text c)) cs)

trailingCommentsDoc : List String -> Doc
trailingCommentsDoc cs = concatD (map (c => Cat (text "  ") (text c)) cs)

variantCommentedDoc : List (String, KindAnn) ->
  Variant ->
  (List String, List String) ->
  Doc
variantCommentedDoc binders v (leading, trailing) =
  Cat
    (commentLinesDoc leading)
    (Cat
      Hardline
      (Cat
        (text "| ")
        (Cat (printVariant binders v) (trailingCommentsDoc trailing))))

dataVariantDocsCommented : List Variant ->
  List (List (String, KindAnn)) ->
  List (List String, List String) ->
  Doc
dataVariantDocsCommented [] _ _ = Nil
dataVariantDocsCommented _ _ [] = Nil
dataVariantDocsCommented (v :: vs) binders (vc :: vcs) =
  let (b, bs) = match binders
    b0 :: rest => (b0, rest)
    [] => ([], padBindersP vs [])
  Cat
    (text " =")
    (nest
      (Cat
        (variantCommentedDoc b v vc)
        (concatD (map2VariantComment vs bs vcs))))

map2VariantComment : List Variant ->
  List (List (String, KindAnn)) ->
  List (List String, List String) ->
  List Doc
map2VariantComment (v :: vs) (b :: bs) (vc :: vcs) =
  variantCommentedDoc b v vc :: map2VariantComment vs bs vcs
map2VariantComment _ _ _ = []

-- `export` above a VALUE-level declaration (a type signature or an extern
-- declaration) sits on its own line, never collapsed onto the signature
-- (STYLE.md §10) — unlike `export data`/`export impl`, which stay collapsed.
valueExportPrefix : Bool -> Doc
valueExportPrefix pub = if pub then Cat (text "export") Hardline else Nil

-- `name args` of a function definition / method clause
defHeader : String -> List Pat -> Doc
defHeader n pats =
  Cat (text n) (concatD (map (p => Cat (text " ") (printPatAtom p)) pats))

-- Trailing-comma pin for an import member list: a recorded trailing comma on
-- one of the declaration's own lines (set by `medaka fmt` per declaration).
importForcedRef : Ref Bool
importForcedRef = Ref False

export
setImportForced : Bool -> Unit
setImportForced b = importForcedRef := b

-- One `bind <host> "<symbol>"` clause, on its own line under the signature.
externBindDoc : ExternBind -> Doc
externBindDoc b =
  Nest 2 (Cat Hardline (text "bind \{b.ebHost} \{escStringLit b.ebSymbol}"))

export
printDecl : Decl -> Doc
printDecl (DTypeSig pub n t _) =
  Cat (valueExportPrefix pub) (Cat (text n) (Cat (text " : ") (sigTypeDoc t)))
printDecl (DExtern (ExternDecl { edPub = pub, edName = n, edTy = t, edBinds = bs, ... })) =
  Cat
    (valueExportPrefix pub)
    (Cat
      (text "extern ")
      (Cat
        (text n)
        (Cat
          (text " : ")
          (Cat (sigTypeDoc t) (concatD (map externBindDoc bs))))))
printDecl (DFunDef pub n pats body _ _) =
  Cat
    (if pub then text "export " else Nil)
    (Cat (defHeader n pats) (printDefRhs body))
printDecl (DLetGroup pub bindings) =
  Cat (if pub then text "export " else Nil) (letGroupDecl bindings)
printDecl (DData { dataVis = vis, dataName = n, dataParams = params, dataParamKinds = kinds, dataExtern = True }) =
  Cat
    (visPrefix vis)
    (Cat (text "extern data ") (Cat (text n) (tyParamsDoc params kinds)))
printDecl (DData { dataVis = vis, dataName = n, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataCtorBinders = binders, dataDerives = derives }) =
  let head = Cat (text "data ") (Cat (text n) (tyParamsDoc params kinds))
  Cat
    (visPrefix vis)
    (Cat head (dataBodyDoc variants (padBindersP variants binders) derives))
printDecl (DTypeAlias { tyAliasPub = pub, tyAliasName = n, tyAliasParams = params, tyAliasParamKinds = kinds, tyAliasRhs = rhs }) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "type ")
      (Cat
        (text n)
        (Cat (tyParamsDoc params kinds) (Cat (text " = ") (printType rhs)))))
printDecl (DNewtype { newtypePub = pub, newtypeName = n, newtypeParams = params, newtypeParamKinds = kinds, newtypeCtor = con, newtypeCtorBinders = binders, newtypeFieldTy = fty, newtypeDerives = derives }) =
  let head = Cat (text "newtype ") (Cat (text n) (tyParamsDoc params kinds))
  let body =
    Cat
      (text " = ")
      (Cat
        (text con)
        (Cat (bindersDoc binders) (Cat (text " ") (printTypeAtom fty))))
  Cat
    (if pub then text "export " else Nil)
    (Cat head (Cat body (group (nest (derivesLineOrInline derives)))))
printDecl (DInterface { pub, def, name, typarams, typaramKinds, supers, methods }) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (if def then text "default " else Nil)
      (Cat
        (text "interface ")
        (Cat
          (text name)
          (Cat
            (tyParamsDoc typarams typaramKinds)
            (Cat (superDoc supers) (if isEmptyL methods then
              Nil
            else
              Cat
                (text " where")
                (methodsBlock (map ifaceMethodPiece methods))))))))
printDecl (DImpl { pub, iface, tys, reqs, methods }) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "impl ")
      (Cat
        (implHead iface tys)
        (Cat (reqsDoc reqs) (if isEmptyL methods then
          Nil
        else
          Cat (text " where") (methodsBlock (map implMethodPiece methods))))))
printDecl (DUse pub path _) =
  Cat
    (if pub then text "export " else Nil)
    (Cat (text "import ") (printUsePath path !importForcedRef))
printDecl (DEffect pub name domain axes _ _) =
  Cat
    (effDeclHead pub)
    (Cat (text name) (Cat (effDomainDoc domain) (effAxesDoc axes)))
printDecl (DProp pub propName propParams _ propBody) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "prop ")
      (Cat
        (text (escStringLit propName))
        (Cat (concatD (map propParamDoc propParams)) (printDefRhs propBody))))
printDecl (DTest pub testName _ testBody) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "test ")
      (Cat (text (escStringLit testName)) (printDefRhs testBody)))
printDecl (DAttrib attrs inner) =
  Cat (concatD (map attrDoc attrs)) (printDecl inner)

methodsBlock : List Piece -> Doc
methodsBlock ps = indentBlock (joinHard (pieceDocsHard ps))

-- prop param: ` (name : ppTy ty)`.
propParamDoc : PropParam -> Doc
propParamDoc (PropParam x _ _ ty) = text " (\{x} : \{ppTy ty})"

attrDoc : Attr -> Doc
attrDoc (AttrDeprecated None) = Cat (text "@deprecated") Hardline
attrDoc (AttrDeprecated (Some msg)) =
  Cat (text ("@deprecated " ++ escStringLit msg)) Hardline
attrDoc AttrInline = Cat (text "@inline") Hardline
attrDoc AttrMustUse = Cat (text "@must_use") Hardline
attrDoc AttrNoInline = Cat (text "@noinline") Hardline

-- `let rec` for the first clause, `with` for the rest (across all bindings).
letGroupDecl : List LetBind -> Doc
letGroupDecl bindings =
  let docs = letGroupDeclGo True bindings
  concatD docs

letGroupDeclGo : Bool -> List LetBind -> List Doc
letGroupDeclGo _ [] = []
letGroupDeclGo first ((LetBind name clauses _ _) :: rest) =
  let r = letGroupBindClauses first name clauses
  match r
    (docs, nextFirst) => docs ++ letGroupDeclGo nextFirst rest

letGroupBindClauses : Bool -> String -> List FunClause -> (List Doc, Bool)
letGroupBindClauses first _ [] = ([], first)
letGroupBindClauses first name (c :: cs) =
  let d = letGroupDeclClause first name c
  let r = letGroupBindClauses False name cs
  match r
    (rest, lastFirst) => (d :: rest, lastFirst)

letGroupDeclClause : Bool -> String -> FunClause -> Doc
letGroupDeclClause first name (FunClause pats body) =
  Cat
    (if first then text "let rec " else Cat Hardline (text "with "))
    (Cat (defHeader name pats) (printDefRhs body))

superDoc : List Super -> Doc
superDoc [] = Nil
superDoc supers =
  Cat (text " requires ") (sepBy (text ", ") (map oneSuper supers))

oneSuper : Super -> Doc
oneSuper (Super { superHead = n, superParams = ps }) =
  Cat (text n) (concatD (map (p => Cat (text " ") (text p)) ps))

ifaceMethodPiece : IfaceMethod -> Piece
ifaceMethodPiece (IfaceMethod n ty None l) = match l
  Some loc => match locSpan loc
    Span s sc _ _ => match unitEndAfter 6 s sc
      (en, ec) =>
        Piece s sc en ec (_ => ifaceMethodDoc (IfaceMethod n ty None l))
  None => Piece 0 0 0 0 (_ => ifaceMethodDoc (IfaceMethod n ty None l))
ifaceMethodPiece (IfaceMethod n ty (Some (MethodDefault clauses)) l) =
  let nameSpan = optionOr noSpan (map locSpan l)
  match mergeSpan nameSpan (spansOf clauseSpan clauses)
    Span s sc en ec => Piece s sc en ec (_ =>
      ifaceMethodDoc (IfaceMethod n ty (Some (MethodDefault clauses)) l))

ifaceMethodDoc : IfaceMethod -> Doc
ifaceMethodDoc (IfaceMethod n ty None _) =
  Cat (text n) (Cat (text " : ") (sigTypeDoc ty))
ifaceMethodDoc (IfaceMethod n _ (Some (MethodDefault clauses)) _) =
  sepBy
    Hardline
    (map
      (c => match c
        FunClause pats body => Cat (defHeader n pats) (printDefRhs body))
      clauses)

implHead : String -> List Ty -> Doc
implHead iface tys =
  Cat (text iface) (concatD (map (t => Cat (text " ") (printTypeAtom t)) tys))

reqsDoc : List Require -> Doc
reqsDoc [] = Nil
reqsDoc reqs = Cat (text " requires ") (sepBy (text ", ") (map oneReq reqs))

oneReq : Require -> Doc
oneReq (Require { requireHead = iface, requireArgs = args }) =
  Cat (text iface) (concatD (map (t => Cat (text " ") (printTypeAtom t)) args))

implMethodPiece : ImplMethod -> Piece
implMethodPiece (ImplMethod n pats body) =
  match mergeSpan (spansOf patSpan pats) (exprSpan body)
    Span s sc en ec => match unitStartAt 2 s sc
      (s2, sc2) =>
        Piece s2 sc2 en ec (_ => implMethodDoc (ImplMethod n pats body))

implMethodDoc : ImplMethod -> Doc
implMethodDoc (ImplMethod n pats body) =
  Cat (defHeader n pats) (printDefRhs body)

-- ── pp_ty (the precedence type printer used by prop params) ─────────
-- Distinct from printType: it parenthesizes by precedence level (0 top,
-- 1 fun-lhs, 2 app-arg).  Exported for `tools/lint.mdk`'s stdlib reference
-- index (this one keeps effect rows).
export
ppTy : Ty -> String
ppTy t = ppTyPrec 0 t

ppTyPrec : Int -> Ty -> String
ppTyPrec _ (TyCon { tyConName = s }) = tyConSurface s
ppTyPrec _ (TyVar s) = s
ppTyPrec _ (TyTuple ts) = "(" ++ joinWith ", " (map (ppTyPrec 0) ts) ++ ")"
ppTyPrec p (TyApp f x) =
  let s = "\{ppTyPrec 1 f} \{ppTyPrec 2 x}"
  if p >= 2 then "(" ++ s ++ ")" else s
ppTyPrec p (TyFun a b) =
  let s = "\{ppTyPrec 1 a} -> \{ppTyPrec 0 b}"
  if p >= 1 then "(" ++ s ++ ")" else s
ppTyPrec p (TyEffect effs tail t) =
  let inside = ppEffInside effs tail
  let s = "<\{inside}> \{ppTyPrec 0 t}"
  if p >= 1 then "(" ++ s ++ ")" else s
-- Intentional cross-file duplicate of doc.mdk's `ppTyP` clause: the two
-- printers are a divergent-by-design pair (doc renders through its own
-- `ppEffInsideDoc`/`ppConstrDoc`), so the shared clause is not consolidated.
-- lint-disable-next-line rule-duplicate-body
ppTyPrec _ (TyRow [] (a :: b :: rest) _) =
  "(\{joinWith " | " (a :: b :: rest)})"
ppTyPrec _ (TyRow effs tail _) = "<\{ppEffInside effs tail}>"
ppTyPrec _ (TyAuth ps _) = authTermsSurface escStringLit ps
ppTyPrec _ (TyNamed n t d) = "(\{n} : \{ppTyPrec 0 t}\{binderDomainSurface d})"
-- A qualified type that is an argument keeps its parentheses, as in doc.mdk.
ppTyPrec p (TyQual t ns _) =
  let s = "\{ppTyPrec 2 t} \{qualifierSource escStringLit ns}"
  if p >= 2 then "(\{s})" else s
ppTyPrec _ (TyConstrained cs t) =
  let csStr = match cs
    [c] => ppConstr c
    _ => "(" ++ joinWith ", " (map ppConstr cs) ++ ")"
  "\{csStr} => \{ppTyPrec 0 t}"

ppEffInside : List EffAtomTy -> List String -> String
ppEffInside effs [] = joinWith ", " (map ppEffAtom effs)
ppEffInside [] tails = joinWith " | " tails
ppEffInside effs tails =
  "\{joinWith ", " (map ppEffAtom effs)} | \{joinWith " | " tails}"

ppEffAtom : EffAtomTy -> String
ppEffAtom a = effAtomSurface escStringLit a

effDomainDoc : Option String -> Doc
effDomainDoc None = Nil
effDomainDoc (Some d) = Cat (text " ") (text d)

effDeclHead : Bool -> Doc
effDeclHead True = text "export effect "
effDeclHead False = text "effect "

ppConstr : Constraint -> String
ppConstr (Constraint { constraintHead = iface, constraintArgs = args }) =
  if isEmptyL args then
    iface
  else
    "\{iface} \{joinWith " " (map (ppTyPrec 2) args)}"

-- ── Public entry points ───────────────────────────

export
exprToString : Expr -> String
exprToString e = render (printExpr precTop e)

-- `exprToString` for text the lexer reads again.  Desugar's generated binders
-- (`$sec$s`, `$do$x`, `$annot$0$`) are not source-spellable, so each distinct
-- one is renamed to a fresh `__pt<n>`; `fmt` and the lint messages keep
-- printing through `exprToString`, which leaves every name as it is.
export
exprToLexableString : Expr -> String
exprToLexableString e = spellGenerated (exprToString e)

-- The right-hand side of a top-level definition, ` = body` with its `where`
-- block, for text the lexer reads again.  The bindings of a `where` see each
-- other and may bind values, which nested `let rec … in` cannot say, so a body
-- that carries one is printed as a definition's, not as an expression.
export
defRhsToLexableString : Expr -> String
defRhsToLexableString e = spellGenerated (render (printDefRhs e))

spellGenerated : String -> String
spellGenerated text =
  let (pieces, rest) = generatedPieces text
  let names = dedup (map snd pieces)
  if isEmptyL names then
    text
  else
    let spelled = spellings (freshNamePrefix 0 text) 0 names
    stringConcat (map (spellPiece spelled) pieces) ++ rest

-- The prefix occurs nowhere in [text], so no spelling can capture a name that
-- is already there.
freshNamePrefix : Int -> String -> String
freshNamePrefix n text =
  let prefix = "__pt\{S.repeat n "x"}"
  if S.contains prefix text then freshNamePrefix (n + 1) text else prefix

spellings : String -> Int -> List String -> List (String, String)
spellings _ _ [] = []
spellings prefix i (g :: rest) =
  (g, "\{prefix}\{intToString i}") :: spellings prefix (i + 1) rest

spellPiece : List (String, String) -> (String, String) -> String
spellPiece spelled (before, g) = before ++ optionOr g (lookupAssoc g spelled)

-- Splits printed source into (verbatim text, the `$`-led name after it) pairs
-- and the text after the last name.  A `$` inside a string literal (an
-- interpolation is code again) or a char or byte literal is text.  The lexer
-- decides what a `'` opens: at a token start it opens a char literal, and a
-- `b` there opens `b'x'` when `readByteLiteral` reads one; after a name
-- character it is that name's prime.
generatedPieces : String -> (List (String, String), String)
generatedPieces text = scanCode 0 0 [] [] False
  where
    cs = stringToChars text
    n = arrayLength cs
    at i = arrayGetUnsafe i cs
    finish from pieces = (reverseL pieces, stringSlice from n text)
    -- `from` starts the pending verbatim text, `stack` holds the open `\{`
    -- brace depths, and `named` says the previous character continues a name.
    scanCode i from stack pieces named =
      if i >= n then
        finish from pieces
      else
        codeAt (at i) i from stack pieces named
    codeAt c i from stack pieces named
      | c == '"' = scanStr (i + 1) from stack pieces
      | c == '$' =
        let j = identEnd (i + 1)
        scanCode
          j
          j
          stack
          ((stringSlice from i text, stringSlice i j text) :: pieces)
          True
      | c == '\'' && not named = match readCharacter cs i
        Ok (_, next) => scanCode next from stack pieces False
        Err _ => scanCode (i + 1) from stack pieces False
      | c == 'b'
        && not named
        && i + 1 < n
        && at (i + 1) == '\'' = match readByteLiteral cs i
        Ok (_, next) => scanCode next from stack pieces False
        Err _ => scanCode (i + 1) from stack pieces True
      | c == '{' = scanCode (i + 1) from (openBrace stack) pieces False
      | c == '}' = match stack
        [] => scanCode (i + 1) from stack pieces False
        1 :: outer => scanStr (i + 1) from outer pieces
        d :: outer => scanCode (i + 1) from (d - 1 :: outer) pieces False
      | otherwise = scanCode (i + 1) from stack pieces (isIdentChar c)
    scanStr i from stack pieces =
      if i >= n then finish from pieces else strAt (at i) i from stack pieces
    strAt c i from stack pieces
      | c == '\\' && i + 1 < n && at (i + 1) == '{' =
        scanCode (i + 2) from (1 :: stack) pieces False
      | c == '\\' = scanStr (i + 2) from stack pieces
      | c == '"' = scanCode (i + 1) from stack pieces False
      | otherwise = scanStr (i + 1) from stack pieces
    identEnd j =
      if j < n && (isIdentChar (at j) || at j == '$') then
        identEnd (j + 1)
      else
        j

openBrace : List Int -> List Int
openBrace [] = []
openBrace (d :: outer) = d + 1 :: outer

export
declToString : Decl -> String
declToString d = render (printDecl d)

-- each decl rendered + a trailing newline, concatenated.
export
programToString : List Decl -> String
programToString decls = stringConcat (map declLine decls)

declLine : Decl -> String
declLine d = render (printDecl d) ++ "\n"

-- `(Host : Prefix, Method : Set)` after a Product domain word.
effAxesDoc : List (String, String) -> Doc
effAxesDoc [] = Nil
effAxesDoc axes =
  Cat
    (text " (")
    (Cat
      (text (joinWith ", " (map (a => "\{fst a} : \{snd a}") axes)))
      (text ")"))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "stripLocE" false) (mem "isPathThrough" false) (mem "firstTyLoc" false) (mem "EffAtomTy" true) (mem "qualifierSource" false) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "ctorBindersSurface" false) (mem "DeriveRef" true) (mem "deriveRefName" false) (mem "dDataUnresolved" false) (mem "KindAnn" true) (mem "tyParamSources" false) (mem "Loc" true) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "useMemberLoc" false) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" true) (mem "Attr" true) (mem "authTermsSurface" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("support" "util") ((mem "u64HalvesHex" false) (mem "i64HalvesLiteral" false) (mem "zipL" false) (mem "joinWith" false) (mem "listLen" false) (mem "allList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "escOneHex2" false) (mem "dedup" false) (mem "initList" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("array") ((mem "partitionPoint" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "sortBy" false) (mem "zipWith" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "hiddenInSource" false) (mem "isUpper" false) (mem "isIdentChar" false))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "readCharacter" false) (mem "readByteLiteral" false))))
(DUse false (UseAlias ("string") "S"))
(DData Public "Doc" () ((variant "Nil" (ConPos)) (variant "Text" (ConPos (TyCon "String"))) (variant "Cat" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Line" (ConPos)) (variant "Softline" (ConPos)) (variant "Hardline" (ConPos)) (variant "BlankLine" (ConPos)) (variant "Nest" (ConPos (TyCon "Int") (TyCon "Doc"))) (variant "Group" (ConPos (TyCon "Doc"))) (variant "FlatAlt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Alt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "AltBelow" (ConPos (TyCon "Int") (TyCon "Doc") (TyCon "Doc"))) (variant "Whole" (ConPos (TyCon "Doc"))) (variant "Hang" (ConPos (TyCon "String") (TyCon "Doc"))) (variant "LineComment" (ConPos (TyCon "String"))) (variant "Fill" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Doc"))))) ())
(DTypeSig false "text" (TyFun (TyCon "String") (TyCon "Doc")))
(DFunDef false "text" ((PVar "s")) (EApp (EVar "Text") (EVar "s")))
(DTypeSig false "group" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "group" ((PVar "d")) (EApp (EVar "Group") (EVar "d")))
(DTypeSig false "trailingCommaDoc" (TyCon "Doc"))
(DFunDef false "trailingCommaDoc" () (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Nil")))
(DTypeSig false "nest" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "nest" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EVar "d")))
(DTypeSig false "sepBy" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "sepBy" (PWild (PList)) (EVar "Nil"))
(DFunDef false "sepBy" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "sepBy" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "Cat") (EVar "x")) (EApp (EApp (EVar "Cat") (EVar "sep")) (EApp (EApp (EVar "sepBy") (EVar "sep")) (EVar "xs")))))
(DTypeSig false "concatD" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "concatD" ((PList)) (EVar "Nil"))
(DFunDef false "concatD" ((PCons (PVar "d") (PVar "ds"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EVar "ds"))))
(DTypeSig false "indentBlock" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "indentBlock" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "d"))))
(DData Public "Mode" () ((variant "Flat" (ConPos)) (variant "Broken" (ConPos))) ())
(DData Public "Item" () ((variant "Item" (ConPos (TyCon "Int") (TyCon "Mode") (TyCon "Doc")))) ())
(DTypeSig false "defaultWidth" (TyCon "Int"))
(DFunDef false "defaultWidth" () (ELit (LInt 80)))
(DTypeSig false "fillFlatDoc" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "fillFlatDoc" (PWild (PList)) (EVar "Nil"))
(DFunDef false "fillFlatDoc" ((PCon "False") (PVar "ds")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds")))
(DFunDef false "fillFlatDoc" ((PCon "True") (PVar "ds")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds"))))
(DTypeSig false "hangInline" (TyFun (TyCon "String") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "hangInline" ((PVar "sep") (PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "d"))))
(DTypeSig false "flatDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "flatDoc" ((PCon "Cat" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "flatDoc") (EVar "a"))) (EApp (EVar "flatDoc") (EVar "b"))))
(DFunDef false "flatDoc" ((PCon "Nest" (PVar "j") (PVar "d"))) (EApp (EApp (EVar "Nest") (EVar "j")) (EApp (EVar "flatDoc") (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Group" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Line")) (EApp (EVar "Text") (ELit (LString " "))))
(DFunDef false "flatDoc" ((PCon "Softline")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "flatDoc") (EVar "b")))
(DFunDef false "flatDoc" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "Whole" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Fill" (PVar "sf") (PVar "ds"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))))
(DFunDef false "flatDoc" ((PCon "Nil")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "Text" (PVar "s"))) (EApp (EVar "Text") (EVar "s")))
(DFunDef false "flatDoc" ((PCon "Hardline")) (EVar "Hardline"))
(DFunDef false "flatDoc" ((PCon "BlankLine")) (EVar "BlankLine"))
(DFunDef false "flatDoc" ((PCon "LineComment" (PVar "c"))) (EApp (EVar "LineComment") (EVar "c")))
(DTypeSig false "fits" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool"))))
(DFunDef false "fits" ((PVar "w") PWild) (EIf (EBinOp "<" (EVar "w") (ELit (LInt 0))) (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fits" (PWild (PList)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (ELit (LInt 1)))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Hardline")) PWild)) (EVar "False"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "BlankLine")) PWild)) (EVar "False"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" (PVar "n") (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "n")) (EVar "defaultWidth")) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "LineComment" PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "LineComment" PWild)) PWild)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "restEndsLine" (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool")))
(DFunDef false "restEndsLine" ((PList)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "restEndsLine") (EVar "z")) (EVar "False")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "LineComment" PWild)) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "spaceRunLen" (TyCon "Int"))
(DFunDef false "spaceRunLen" () (ELit (LInt 64)))
(DTypeSig false "spaceRun" (TyCon "String"))
(DFunDef false "spaceRun" () (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "spaceRunLen")) (ELit (LChar " ")))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EBinOp "<=" (EVar "n") (EVar "spaceRunLen")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "n")) (EVar "spaceRun")) (EIf (EVar "otherwise") (EBinOp "++" (EVar "spaceRun") (EApp (EVar "spaces") (EBinOp "-" (EVar "n") (EVar "spaceRunLen")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "newlineStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "newlineStr" ((PVar "i")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "spaces") (EVar "i"))))
(DTypeSig false "itemBroken" (TyFun (TyCon "Item") (TyCon "Item")))
(DFunDef false "itemBroken" ((PCon "Item" (PVar "i") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")))
(DTypeSig false "go" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "go" (PWild (PList)) (EListLit))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EVar "z")))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EVar "z")))
(DFunDef false "go" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Line")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "z"))))
(DFunDef false "go" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Softline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "z"))))
(DFunDef false "go" (PWild (PCons (PCon "Item" (PVar "i") PWild (PCon "Hardline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "z"))))
(DFunDef false "go" (PWild (PCons (PCon "Item" PWild PWild (PCon "BlankLine")) (PVar "z"))) (EBinOp "::" (ELit (LString "\n")) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Group" (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "flat") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EVar "flat")) (EApp (EApp (EVar "go") (EVar "col")) (EVar "flat")) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")) (EVar "z")))))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "b")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "FlatAlt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "a")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Alt" (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "b")) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "Alt") (EVar "a")) (EVar "b"))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "inline") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "i")) (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "Flat")) (EVar "d")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "d"))))) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "inline")) (EVar "z"))))))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "LineComment" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "s")))) (EApp (EApp (EVar "map") (EVar "itemBroken")) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Fill" PWild (PList))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EVar "z")))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "False") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "True") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EBlock (DoLet false false (PVar "rest") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "col")) (ELit (LInt 1)))) (EListLit (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "rest"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "rest")))))))
(DTypeSig true "render" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "render" ((PVar "doc")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit (EApp (EApp (EApp (EVar "Item") (ELit (LInt 0))) (EVar "Broken")) (EVar "doc"))))))
(DTypeSig false "goFlat" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "goFlat" ((PList)) (EListLit))
(DFunDef false "goFlat" ((PCons (PCon "Nil") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Text" (PVar "s")) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Line") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Softline") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Hardline") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "BlankLine") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Cat" (PVar "a") (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "z")))))
(DFunDef false "goFlat" ((PCons (PCon "Nest" PWild (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Group" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "FlatAlt" PWild (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "b") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Alt" (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "AltBelow" PWild (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Whole" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Hang" (PVar "sep") (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")) (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "LineComment" (PVar "s")) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Fill" (PVar "sf") (PVar "ds")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds")) (EVar "z"))))
(DTypeSig false "renderFlat" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "renderFlat" ((PVar "d")) (EApp (EVar "stringConcat") (EApp (EVar "goFlat") (EListLit (EVar "d")))))
(DData Public "PComment" () ((variant "PComment" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "String") (TyCon "Bool")))) ())
(DTypeSig false "pcLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcLine" ((PCon "PComment" (PVar "l") PWild PWild PWild)) (EVar "l"))
(DTypeSig false "pcText" (TyFun (TyCon "PComment") (TyCon "String")))
(DFunDef false "pcText" ((PCon "PComment" PWild PWild (PVar "t") PWild)) (EVar "t"))
(DTypeSig false "pcCol" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcCol" ((PCon "PComment" PWild (PVar "c") PWild PWild)) (EVar "c"))
(DTypeSig false "pcStandalone" (TyFun (TyCon "PComment") (TyCon "Bool")))
(DFunDef false "pcStandalone" ((PCon "PComment" PWild PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig false "pcEndLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcEndLine" ((PCon "PComment" (PVar "l") PWild (PVar "t") PWild)) (EBinOp "+" (EVar "l") (EApp (EApp (EVar "countNewlines") (EApp (EVar "stringToChars") (EVar "t"))) (ELit (LInt 0)))))
(DTypeSig false "countNewlines" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "countNewlines" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "commentsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "commentsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "commentBoundRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentBoundRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "commentsUsedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentsUsedRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "setComments" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "setComments" ((PVar "cs") (PVar "bound")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (ELit (LInt 0))))))
(DTypeSig false "declBoundRef" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "declBoundRef" () (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EVar "False"))))
(DTypeSig true "takeLeftoverComments" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "takeLeftoverComments" (PWild) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EListLit))) (DoExpr (EVar "cs"))))
(DTypeSig true "commentsPlaced" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "commentsPlaced" (PWild) (EUnOp "!" (EVar "commentsUsedRef")))
(DTypeSig false "popBefore" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "popBefore" ((PVar "line")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "spanBefore" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment"))))))
(DFunDef false "spanBefore" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanBefore" ((PVar "line") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "<" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "popTrailingAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popTrailingAt" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partTrailing") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partTrailing" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partTrailing" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp ">" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EApp (EVar "not") (EApp (EVar "pcStandalone") (EVar "c")))) (EBinOp ">=" (EApp (EVar "pcCol") (EVar "c")) (EVar "col"))) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EVar "c") (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "popDanglingBefore" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popDanglingBefore" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partDangling") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partDangling" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partDangling" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PCon "PComment" (PVar "cl") (PVar "cc") (PVar "t") (PVar "st")) (PVar "rest"))) (EIf (EBinOp ">=" (EVar "cl") (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "rest"))) (EIf (EBinOp ">=" (EVar "cc") (EVar "col")) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "withBound" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withBound" ((PVar "b") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "narrowed") (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (EVar "saved")))) (DoExpr (EIf (EVar "narrowed") (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "b")) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig false "withinBrackets" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withinBrackets" ((PVar "close") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EIf (EBinOp ">" (EVar "close") (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "close") (EVar "True"))) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EApp (EVar "withBound") (EVar "close")) (EVar "mk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig false "noClaimRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "noClaimRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "noClaimDoc" (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "noClaimDoc" ((PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "noClaimRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "True"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig false "pendingWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "pendingWithin" ((PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "anyWithin") (EVar "lo")) (EVar "hi")) (EUnOp "!" (EVar "commentsRef"))))
(DTypeSig false "anyWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyCon "Bool")))))
(DFunDef false "anyWithin" ((PVar "lo") (PVar "hi") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "c") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EApp (EVar "pcLine") (EVar "c")) (EVar "lo")) (EBinOp "<=" (EApp (EVar "pcLine") (EVar "c")) (EVar "hi"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DData Private "Span" () ((variant "Span" (ConNamed (field "startLine" (TyCon "Int")) (field "startCol" (TyCon "Int")) (field "endLine" (TyCon "Int")) (field "endCol" (TyCon "Int"))))) ())
(DTypeSig false "noSpan" (TyCon "Span"))
(DFunDef false "noSpan" () (EApp (EApp (EApp (EApp (EVar "Span") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "mergeSpan" (TyFun (TyCon "Span") (TyFun (TyCon "Span") (TyCon "Span"))))
(DFunDef false "mergeSpan" ((PAs "a" (PCon "Span" (PVar "a1") (PVar "c1") (PVar "b1") (PVar "d1"))) (PAs "b" (PCon "Span" (PVar "a2") (PVar "c2") (PVar "b2") (PVar "d2")))) (EIf (EBinOp "==" (EVar "a1") (ELit (LInt 0))) (EVar "b") (EIf (EBinOp "==" (EVar "a2") (ELit (LInt 0))) (EVar "a") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "earliest") (ETuple (EVar "a1") (EVar "c1"))) (ETuple (EVar "a2") (EVar "c2"))) (arm (PTuple (PVar "sl") (PVar "sc")) () (EMatch (EApp (EApp (EVar "latest") (ETuple (EVar "b1") (EVar "d1"))) (ETuple (EVar "b2") (EVar "d2"))) (arm (PTuple (PVar "el") (PVar "ec")) () (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earliest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "earliest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "<=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig false "latest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "latest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp ">" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp ">=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig false "spansOf" (TyFun (TyFun (TyVar "a") (TyCon "Span")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Span"))))
(DFunDef false "spansOf" (PWild (PList)) (EVar "noSpan"))
(DFunDef false "spansOf" ((PVar "f") (PList (PVar "x"))) (EApp (EVar "f") (EVar "x")))
(DFunDef false "spansOf" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "spansOf") (EVar "f")) (EVar "xs"))))
(DTypeSig false "locSpan" (TyFun (TyCon "Loc") (TyCon "Span")))
(DFunDef false "locSpan" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DTypeSig false "exprSpan" (TyFun (TyCon "Expr") (TyCon "Span")))
(DFunDef false "exprSpan" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "exprSpan" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "ELet" PWild PWild (PVar "p") (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "rhs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DFunDef false "exprSpan" ((PCon "EMatch" (PVar "sc") (PVar "arms"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "sc"))) (EApp (EApp (EVar "spansOf") (EVar "armSpan")) (EVar "arms"))))
(DFunDef false "exprSpan" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "letBindSpan")) (EVar "binds"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "spansOf") (EVar "guardArmSpan")) (EVar "arms")))
(DFunDef false "exprSpan" ((PVar "e")) (EApp (EApp (EVar "spansOf") (EVar "exprSpan")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "kvSpan" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Span")))
(DFunDef false "kvSpan" ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "k"))) (EApp (EVar "exprSpan") (EVar "v"))))
(DTypeSig false "letBindSpan" (TyFun (TyCon "LetBind") (TyCon "Span")))
(DFunDef false "letBindSpan" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses")))
(DTypeSig false "clauseSpan" (TyFun (TyCon "FunClause") (TyCon "Span")))
(DFunDef false "clauseSpan" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig false "patSpan" (TyFun (TyCon "Pat") (TyCon "Span")))
(DFunDef false "patSpan" ((PCon "PVar" PWild (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "patSpan" ((PCon "PAs" PWild (PVar "l") PWild (PVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p"))))
(DFunDef false "patSpan" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "a"))) (EApp (EVar "patSpan") (EVar "b"))))
(DFunDef false "patSpan" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PRec" PWild PWild (PVar "fs") PWild)) (EApp (EApp (EVar "spansOf") (EVar "recPatFieldSpan")) (EVar "fs")))
(DFunDef false "patSpan" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "patSpan") (EVar "p")))
(DFunDef false "patSpan" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EMatch (EApp (EVar "firstTyLoc") (EVar "t")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "locSpan") (EVar "l")))) (arm (PCon "None") () (EApp (EVar "patSpan") (EVar "p")))))
(DFunDef false "patSpan" (PWild) (EVar "noSpan"))
(DTypeSig false "recPatFieldSpan" (TyFun (TyCon "RecPatField") (TyCon "Span")))
(DFunDef false "recPatFieldSpan" ((PCon "RecPatField" PWild (PVar "l") PWild (PVar "q"))) (EMatch (EVar "q") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p")))) (arm (PCon "None") () (EApp (EVar "locSpan") (EVar "l")))))
(DTypeSig false "guardSpan" (TyFun (TyCon "Guard") (TyCon "Span")))
(DFunDef false "guardSpan" ((PCon "GBool" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "guardSpan" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DTypeSig false "armSpan" (TyFun (TyCon "Arm") (TyCon "Span")))
(DFunDef false "armSpan" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DTypeSig false "guardArmSpan" (TyFun (TyCon "GuardArm") (TyCon "Span")))
(DFunDef false "guardArmSpan" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig false "stmtSpan" (TyFun (TyCon "DoStmt") (TyCon "Span")))
(DFunDef false "stmtSpan" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "stmtSpan" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DData Private "Piece" () ((variant "Piece" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyFun (TyCon "Unit") (TyCon "Doc"))))) ())
(DData Private "PieceOut" () ((variant "PieceOut" (ConPos (TyCon "Bool") (TyCon "Doc")))) ())
(DTypeSig false "pieceOutDoc" (TyFun (TyCon "PieceOut") (TyCon "Doc")))
(DFunDef false "pieceOutDoc" ((PCon "PieceOut" PWild (PVar "d"))) (EVar "d"))
(DTypeSig false "exprPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "exprPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))))))
(DTypeSig false "pieceDocs" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))
(DFunDef false "pieceDocs" ((PVar "sepAfter") (PVar "ps")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "bracketed")) (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoLet false false (PVar "deeper") (EIf (EVar "bracketed") (ELit (LInt 0)) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "sepAfter")) (EBinOp "+" (EApp (EVar "firstPieceCol") (EVar "ps")) (EVar "deeper"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig false "pieceDocsHard" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut"))))
(DFunDef false "pieceDocsHard" ((PVar "ps")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "noSep")) (EApp (EVar "firstPieceCol") (EVar "ps"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig false "firstPieceCol" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Int")))
(DFunDef false "firstPieceCol" ((PCons (PCon "Piece" PWild (PVar "sc") PWild PWild PWild) PWild)) (EVar "sc"))
(DFunDef false "firstPieceCol" ((PList)) (ELit (LInt 0)))
(DTypeSig false "pieceDocsGo" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))))
(DFunDef false "pieceDocsGo" ((PVar "sepAfter") (PVar "dangCol") (PVar "prevEnd0") (PVar "pieces")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "prevEnd") (PCons (PCon "Piece" (PVar "s") (PVar "_sc") (PVar "en") (PVar "ec") (PVar "mk")) (PVar "rest"))) (EBlock (DoLet false false (PVar "isLast") (EApp (EVar "isEmptyL") (EVar "rest"))) (DoLet false false (PVar "bound") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "nextStart") (EMatch (EVar "rest") (arm (PCons (PCon "Piece" (PVar "s2") PWild PWild PWild PWild) PWild) () (EIf (EBinOp ">" (EVar "s2") (ELit (LInt 0))) (EVar "s2") (EVar "bound"))) (arm (PList) () (EVar "bound")))) (DoLet false false (PVar "claim") (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef")))) (DoLet false false (PVar "leading") (EIf (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoLet false false (PVar "firstLine") (EMatch (EVar "leading") (arm (PCons (PVar "c") PWild) () (EApp (EVar "pcLine") (EVar "c"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "blankBefore") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "prevEnd") (ELit (LInt 0))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "-" (EVar "firstLine") (EVar "prevEnd")) (ELit (LInt 2))))) (DoLet false false (PVar "leadDoc") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (DoLet false false (PVar "trailing") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "en") (ELit (LInt 0)))) (EBinOp ">" (EVar "nextStart") (EVar "en"))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "nextStart"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EVar "trailing")))) (DoLet false false (PVar "dangling") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EVar "isLast")) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp "==" (EVar "nextStart") (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))))) (EApp (EApp (EVar "popDanglingBefore") (EVar "nextStart")) (EVar "dangCol")) (EListLit))) (DoLet false false (PVar "dangDoc") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "dangling")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "Cat") (EVar "leadDoc")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "sepAfter") (EVar "isLast"))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EVar "dangDoc")))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "PieceOut") (EVar "blankBefore")) (EVar "out")) (EApp (EApp (EVar "go") (EIf (EBinOp ">" (EVar "en") (ELit (LInt 0))) (EVar "en") (EVar "prevEnd"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "prevEnd0")) (EVar "pieces"))))
(DTypeSig false "leadingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Doc"))))
(DFunDef false "leadingCommentsDoc" ((PList) PWild) (EVar "Nil"))
(DFunDef false "leadingCommentsDoc" ((PCons (PVar "c") (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "nextLine") (EMatch (EVar "rest") (arm (PCons (PVar "c2") PWild) () (EApp (EVar "pcLine") (EVar "c2"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "gap") (EIf (EBinOp ">=" (EBinOp "-" (EVar "nextLine") (EApp (EVar "pcEndLine") (EVar "c"))) (ELit (LInt 2))) (EVar "BlankLine") (EVar "Nil"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))) (EApp (EApp (EVar "Cat") (EVar "gap")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "leadingCommentsDoc") (EVar "rest")) (EVar "s"))))))))
(DTypeSig false "noSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "noSep" (PWild) (EVar "Nil"))
(DTypeSig false "soloDoc" (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "soloDoc" ((PVar "e") (PVar "mk")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EVar "joinLine") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "mk"))))))))
(DTypeSig false "commaSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "commaSep" ((PVar "isLast")) (EIf (EVar "isLast") (EVar "trailingCommaDoc") (EApp (EVar "text") (ELit (LString ",")))))
(DTypeSig false "joinHard" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHard" ((PList)) (EVar "Nil"))
(DFunDef false "joinHard" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))
(DTypeSig false "joinHardRest" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHardRest" ((PList)) (EVar "Nil"))
(DFunDef false "joinHardRest" ((PCons (PCon "PieceOut" (PVar "blank") (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EIf (EVar "blank") (EVar "BlankLine") (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))))
(DTypeSig false "joinLine" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinLine" ((PList)) (EVar "Nil"))
(DFunDef false "joinLine" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "pieceOutDoc") (EVar "p"))))) (EVar "rest")))))
(DTypeSig false "anyCommented" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Bool")))
(DFunDef false "anyCommented" ((PList)) (EVar "False"))
(DFunDef false "anyCommented" ((PVar "ps")) (EBlock (DoLet false false (PVar "lo") (EFieldAccess (EApp (EApp (EVar "spansOf") (EVar "pieceSpan")) (EVar "ps")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "lo") (ELit (LInt 0))) (EApp (EApp (EVar "pendingWithin") (EVar "lo")) (EBinOp "-" (EUnOp "!" (EVar "commentBoundRef")) (ELit (LInt 1))))))))
(DTypeSig false "pieceSpan" (TyFun (TyCon "Piece") (TyCon "Span")))
(DFunDef false "pieceSpan" ((PCon "Piece" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec") PWild)) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")))
(DTypeSig false "bracketedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "bracketedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "bracketed" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "bracketed" ((PVar "inside") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "bracketedRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "inside"))) (DoLet false false (PVar "made") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "saved"))) (DoExpr (EVar "made"))))
(DTypeSig false "delimitedPieces" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc"))))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Softline"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))))
(DTypeSig false "filledDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PVar "items")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EApp (EVar "Fill") (EVar "False")) (EApp (EVar "commaJoinFill") (EVar "items")))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))
(DTypeSig false "commaJoinFill" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "Doc"))))
(DFunDef false "commaJoinFill" ((PList)) (EListLit))
(DFunDef false "commaJoinFill" ((PList (PVar "d"))) (EListLit (EVar "d")))
(DFunDef false "commaJoinFill" ((PCons (PVar "d") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ",")))) (EApp (EVar "commaJoinFill") (EVar "ds"))))
(DTypeSig false "bracedPieces" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedPieces" ((PVar "open_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (ELit (LString "}")))))
(DFunDef false "bracedPieces" ((PVar "open_") (PVar "forced") (PVar "ps")) (EApp (EApp (EApp (EVar "bracedAfter") (EApp (EVar "text") (EVar "open_"))) (EVar "forced")) (EVar "ps")))
(DTypeSig false "bracedAfter" (TyFun (TyCon "Doc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedAfter" ((PVar "openD") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "openD")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Line"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "}"))))))))))
(DTypeSig false "trailingCommasRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trailingCommasRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setTrailingCommas" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setTrailingCommas" ((PVar "cs")) (EApp (EApp (EVar "$setRef") (EVar "trailingCommasRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpPos")) (EVar "cs")))))
(DTypeSig false "cmpPos" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpPos" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "==" (EVar "l1") (EVar "l2")) (EApp (EApp (EVar "compare") (EVar "c1")) (EVar "c2")) (EApp (EApp (EVar "compare") (EVar "l1")) (EVar "l2"))))
(DTypeSig false "posLowerBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "posLowerBound" ((PVar "arr") (PVar "line") (PVar "col")) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<" (EVar "c") (EVar "col")))))) (EVar "arr")))
(DTypeSig false "inHoleRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "inHoleRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "literalForced" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))
(DFunDef false "literalForced" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "trailingCommasRef"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "posLowerBound") (EVar "arr")) (EVar "el")) (EVar "ec"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "inHoleRef"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (ETuple (EVar "el") (EVar "ec")))))))
(DFunDef false "literalForced" ((PCon "None")) (EVar "False"))
(DTypeSig false "escapeCharLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeCharLit" ((PVar "c")) (EMatch (EApp (EVar "shortCharEscape") (EVar "c")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1))) (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EVar "c")))))))
(DTypeSig false "shortCharEscape" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "shortCharEscape" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "'"))) (EApp (EVar "Some") (ELit (LString "\\'"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\\"))) (EApp (EVar "Some") (ELit (LString "\\\\"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\n"))) (EApp (EVar "Some") (ELit (LString "\\n"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\t"))) (EApp (EVar "Some") (ELit (LString "\\t"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\r"))) (EApp (EVar "Some") (ELit (LString "\\r"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\0"))) (EApp (EVar "Some") (ELit (LString "\\0"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "escapeByteLit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escapeByteLit" ((PVar "n")) (EMatch (EApp (EVar "charFromCode") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EBlock (DoLet false false (PVar "s") (EApp (EVar "charToStr") (EVar "c"))) (DoExpr (EMatch (EApp (EVar "shortCharEscape") (EVar "s")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 32))) (EBinOp "<" (EVar "n") (ELit (LInt 127)))) (EVar "s") (EApp (EVar "byteHexEscape") (EVar "n")))))))) (arm (PCon "None") () (EApp (EVar "byteHexEscape") (EVar "n")))))
(DTypeSig false "byteHexEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "byteHexEscape" ((PVar "n")) (EBinOp "++" (ELit (LString "\\x")) (EApp (EVar "Hex.encodeUpper") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (EVar "n"))))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "codeHex") (EVar "n")))) (ELit (LString "}"))))
(DTypeSig false "codeHex" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeHex" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 256))) (EApp (EVar "escOneHex2") (EVar "n")) (EBinOp "++" (EApp (EVar "codeHex") (EBinOp "/" (EVar "n") (ELit (LInt 256)))) (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))))
(DTypeSig false "escStringLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStringLit" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "hidden") (EIf (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (ELit (LInt 0))) (EVar "hiddenAlone") (EVar "hiddenInSource"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hidden")) (EVar "cs")))) (ELit (LString "\""))))))
(DTypeSig false "allHiddenAlone" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allHiddenAlone" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "escSChars" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escSChars" ((PVar "hidden") (PVar "cs")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "escSOne") (EVar "hidden")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "escSOne" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "escSOne" ((PVar "hidden") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\0"))) (ELit (LString "\\0")) (EIf (EApp (EVar "hidden") (EApp (EVar "charCode") (EVar "c"))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "printLit" (TyFun (TyCon "Lit") (TyCon "Doc")))
(DFunDef false "printLit" ((PCon "LInt" (PVar "n"))) (EApp (EVar "text") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "printLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "text") (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString ".")))) (EBinOp "++" (EVar "s") (ELit (LString "0"))) (EVar "s"))))))
(DFunDef false "printLit" ((PCon "LString" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "s"))))
(DFunDef false "printLit" ((PCon "LChar" (PVar "c"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "escapeCharLit") (EVar "c"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "b'")) (EApp (EVar "escapeByteLit") (EVar "n"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LBool" (PVar "b"))) (EApp (EVar "text") (EIf (EVar "b") (ELit (LString "True")) (ELit (LString "False")))))
(DFunDef false "printLit" ((PCon "LUnit")) (EApp (EVar "text") (ELit (LString "()"))))
(DFunDef false "printLit" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))))
(DFunDef false "printLit" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EApp (EApp (EVar "i64HalvesLiteral") (EVar "hi")) (EVar "lo"))))
(DTypeSig false "isNegLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isNegLit" ((PCon "LInt" (PVar "n"))) (EBinOp "<" (EVar "n") (ELit (LInt 0))))
(DFunDef false "isNegLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "-")))))))
(DFunDef false "isNegLit" ((PCon "LI64" (PVar "hi") PWild)) (EBinOp ">=" (EVar "hi") (ELit (LInt 2147483648))))
(DFunDef false "isNegLit" (PWild) (EVar "False"))
(DTypeSig false "tyConSurface" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple2__"))) (ELit (LString "(,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple3__"))) (ELit (LString "(,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple4__"))) (ELit (LString "(,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple5__"))) (ELit (LString "(,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple6__"))) (ELit (LString "(,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple7__"))) (ELit (LString "(,,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple8__"))) (ELit (LString "(,,,,,,,)")))
(DFunDef false "tyConSurface" ((PVar "n")) (EVar "n"))
(DTypeSig false "printType" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printType" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printType" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printType" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " -> ")))) (EApp (EVar "printType") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printType")) (EVar "ts")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EVar "inside")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "> ")))) (EApp (EVar "printRowResult") (EVar "t"))))))))
(DFunDef false "printType" ((PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyRow" (PVar "es") (PVar "tail") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (EApp (EVar "text") (ELit (LString ">"))))))
(DFunDef false "printType" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EVar "text") (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps"))))
(DFunDef false "printType" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printType" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")")))))))))
(DFunDef false "printType" ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString ""))))))
(DTypeSig false "constraintsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Doc")))
(DFunDef false "constraintsDoc" ((PList (PVar "c"))) (EApp (EVar "printConstraint") (EVar "c")))
(DFunDef false "constraintsDoc" ((PVar "cs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printConstraint")) (EVar "cs")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "sigTypeDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "sigTypeDoc" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =>")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "t"))))))))
(DFunDef false "sigTypeDoc" ((PVar "t")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "arrowChain") (EVar "t")))))
(DTypeSig false "arrowChain" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "arrowChain" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ->")))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "b"))))))
(DFunDef false "arrowChain" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "effectInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc"))))
(DFunDef false "effectInside" ((PVar "es") (PList)) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "effAtomDoc")) (EVar "es"))))
(DFunDef false "effectInside" ((PList) (PVar "tails")) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))
(DFunDef false "effectInside" ((PVar "es") (PVar "tails")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "effAtomDoc")) (EVar "es")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))))
(DTypeSig false "effAtomDoc" (TyFun (TyCon "EffAtomTy") (TyCon "Doc")))
(DFunDef false "effAtomDoc" ((PVar "a")) (EApp (EVar "text") (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a"))))
(DTypeSig false "printConstraint" (TyFun (TyCon "Constraint") (TyCon "Doc")))
(DFunDef false "printConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "a"))))) (EVar "args")))))
(DTypeSig false "printRowResult" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printRowResult" ((PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "ns")) (EVar "l"))))
(DFunDef false "printRowResult" ((PVar "t")) (EApp (EVar "printTypeAppLhs") (EVar "t")))
(DTypeSig false "printTypeAtom" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAtom" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printTypeAtom" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printTypeAtom" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "printType") (EApp (EVar "TyTuple") (EVar "ts"))))
(DFunDef false "printTypeAtom" ((PCon "TyRow" (PVar "es") (PVar "tail") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "tail")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyAuth" (PVar "p") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "d"))))
(DFunDef false "printTypeAtom" ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "printTypeFunLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeFunLhs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tail")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "printTypeAppLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAppLhs" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))))
(DFunDef false "printTypeAppLhs" ((PVar "t")) (EApp (EVar "printTypeAtom") (EVar "t")))
(DTypeSig false "printPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPat" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (ELit (LString "_")) (EVar "x"))))
(DFunDef false "printPat" ((PCon "PWild")) (EApp (EVar "text") (ELit (LString "_"))))
(DFunDef false "printPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPat") (EVar "p")))
(DFunDef false "printPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PList))) (EApp (EVar "text") (EVar "c")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PVar "pats"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EVar "text") (ELit (LString ")")))))))
(DFunDef false "printPat" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatAtom") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " :: ")))) (EApp (EVar "printPatNoBareOr") (EVar "b")))))
(DFunDef false "printPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printPatArm")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printPatListElem")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString "]"))))))
(DFunDef false "printPat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EVar "map") (EVar "printPatArm")) (EVar "ps"))))
(DFunDef false "printPat" ((PCon "PAs" (PVar "x") PWild PWild (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EVar "printPatAtom") (EVar "inner")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PList) (PCon "False"))) (EApp (EVar "text") (EBinOp "++" (EVar "name") (ELit (LString " {}")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PVar "fields") (PVar "rest"))) (EBlock (DoLet false false (PVar "fieldDocs") (EApp (EApp (EVar "map") (EVar "recPatFieldDoc")) (EVar "fields"))) (DoLet false false (PVar "all") (EIf (EVar "rest") (EBinOp "++" (EVar "fieldDocs") (EListLit (EApp (EVar "text") (ELit (LString "..."))))) (EVar "fieldDocs"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EVar "all"))) (EApp (EVar "text") (ELit (LString " }")))))))))
(DFunDef false "printPat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLit") (EVar "lo"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EVar "printLit") (EVar "hi")))))
(DFunDef false "printPat" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "recPatFieldDoc" (TyFun (TyCon "RecPatField") (TyCon "Doc")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "None"))) (EApp (EVar "text") (EVar "k")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "Some" (PVar "q")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printPatNoBareOr") (EVar "q")))))
(DTypeSig false "printPatAtom" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatAtom" ((PCon "PVar" (PVar "x") (PVar "l") (PVar "bid"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EVar "bid"))))
(DFunDef false "printPatAtom" ((PCon "PWild")) (EApp (EVar "printPat") (EVar "PWild")))
(DFunDef false "printPatAtom" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatAtom") (EVar "p")))
(DFunDef false "printPatAtom" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printPat") (EApp (EVar "PLit") (EVar "l"))))
(DFunDef false "printPatAtom" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PTuple") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PList" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PList") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EVar "fs")) (EVar "r")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatAtom" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl"))))
(DFunDef false "printPatAtom" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EVar "printPat") (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "t"))))
(DFunDef false "printPatAtom" ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "lamParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc")))
(DFunDef false "lamParamsDoc" ((PCons (PVar "p") (PAs "rest" (PCons PWild PWild)))) (EBlock (DoLet false false (PVar "first") (EIf (EApp (EVar "isBareCtorPat") (EVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPatAtom") (EVar "p")))) (DoExpr (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EBinOp "::" (EVar "first") (EApp (EApp (EVar "map") (EVar "printPatAtom")) (EVar "rest")))))))
(DFunDef false "lamParamsDoc" ((PVar "pats")) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "map") (EVar "printPatAtom")) (EVar "pats"))))
(DTypeSig false "isBareCtorPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBareCtorPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "isBareCtorPat") (EVar "p")))
(DFunDef false "isBareCtorPat" ((PCon "PCon" PWild PWild (PList))) (EVar "True"))
(DFunDef false "isBareCtorPat" ((PCon "PLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "isBareCtorPat" (PWild) (EVar "False"))
(DTypeSig false "printPatNoBareOr" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatNoBareOr" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EVar "POr") (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatNoBareOr" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatNoBareOr") (EVar "p")))
(DFunDef false "printPatNoBareOr" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
(DTypeSig false "printPatListElem" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatListElem" ((PCon "POr" (PVar "ps"))) (EApp (EVar "printPatNoBareOr") (EApp (EVar "POr") (EVar "ps"))))
(DFunDef false "printPatListElem" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatListElem") (EVar "p")))
(DFunDef false "printPatListElem" ((PVar "p")) (EApp (EVar "printPatArm") (EVar "p")))
(DTypeSig false "printPatArm" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatArm" ((PCon "PCon" (PVar "c") PWild (PCons (PVar "p") (PVar "ps")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "q"))))) (EBinOp "::" (EVar "p") (EVar "ps"))))))
(DFunDef false "printPatArm" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatArm") (EVar "p")))
(DFunDef false "printPatArm" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
(DTypeSig false "precTop" (TyCon "Int"))
(DFunDef false "precTop" () (ELit (LInt 0)))
(DTypeSig false "precAssign" (TyCon "Int"))
(DFunDef false "precAssign" () (ELit (LInt 1)))
(DTypeSig false "precPipe" (TyCon "Int"))
(DFunDef false "precPipe" () (ELit (LInt 2)))
(DTypeSig false "precCompose" (TyCon "Int"))
(DFunDef false "precCompose" () (ELit (LInt 3)))
(DTypeSig false "precOr" (TyCon "Int"))
(DFunDef false "precOr" () (ELit (LInt 4)))
(DTypeSig false "precAnd" (TyCon "Int"))
(DFunDef false "precAnd" () (ELit (LInt 5)))
(DTypeSig false "precCmp" (TyCon "Int"))
(DFunDef false "precCmp" () (ELit (LInt 6)))
(DTypeSig false "precCons" (TyCon "Int"))
(DFunDef false "precCons" () (ELit (LInt 7)))
(DTypeSig false "precAppend" (TyCon "Int"))
(DFunDef false "precAppend" () (ELit (LInt 8)))
(DTypeSig false "precAdd" (TyCon "Int"))
(DFunDef false "precAdd" () (ELit (LInt 9)))
(DTypeSig false "precMul" (TyCon "Int"))
(DFunDef false "precMul" () (ELit (LInt 10)))
(DTypeSig false "precInfix" (TyCon "Int"))
(DFunDef false "precInfix" () (ELit (LInt 11)))
(DTypeSig false "precApp" (TyCon "Int"))
(DFunDef false "precApp" () (ELit (LInt 12)))
(DTypeSig false "precUnary" (TyCon "Int"))
(DFunDef false "precUnary" () (ELit (LInt 13)))
(DTypeSig false "precPostfix" (TyCon "Int"))
(DFunDef false "precPostfix" () (ELit (LInt 14)))
(DTypeSig false "precAtom" (TyCon "Int"))
(DFunDef false "precAtom" () (ELit (LInt 15)))
(DTypeSig false "binopPrec" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "binopPrec" ((PVar "op")) (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EVar "precAssign") (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EVar "precPipe") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<<"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "||"))) (EVar "precOr") (EIf (EBinOp "==" (EVar "op") (ELit (LString "&&"))) (EVar "precAnd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "precCons") (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EVar "precAppend") (EIf (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "*"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (EVar "precMul") (EIf (EVar "otherwise") (EVar "precInfix") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))))))))))))
(DTypeSig false "isRightAssoc" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRightAssoc" ((PLit (LString "::"))) (EVar "True"))
(DFunDef false "isRightAssoc" ((PLit (LString ":="))) (EVar "True"))
(DFunDef false "isRightAssoc" (PWild) (EVar "False"))
(DTypeSig false "exprPrec" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "exprPrec" ((PCon "ELit" (PVar "l"))) (EIf (EApp (EVar "isNegLit") (EVar "l")) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVar" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERef" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodRef" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictApp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ETuple" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EArrayLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EListLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMapLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESetLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EStringInterp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordCreate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordUpdate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVariantUpdate" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeList" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeArray" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESlice" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EFieldAccess" PWild PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EIndex" PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EUnOp" PWild PWild PWild)) (EVar "precUnary"))
(DFunDef false "exprPrec" ((PCon "EApp" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EInfix" PWild PWild PWild)) (EVar "precInfix"))
(DFunDef false "exprPrec" ((PCon "EBinOp" (PVar "op") PWild PWild PWild)) (EApp (EVar "binopPrec") (EVar "op")))
(DFunDef false "exprPrec" ((PCon "ESection" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EAsPat" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EOrPat" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELam" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELet" PWild PWild PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELetGroup" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EIf" PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EMatch" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EBlock" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EDo" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EHeadAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EGuards" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EVarAt" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
(DFunDef false "exprPrec" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
(DTypeSig false "isKeywordBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isKeywordBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "ifLetParts" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "ifLetParts" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" (PVar "sc") (PList (PCon "Arm" (PVar "p") (PList) (PVar "t")) (PCon "Arm" (PCon "PVar" (PVar "miss") PWild PWild) (PList) (PVar "els")))) ((GBool (EBinOp "==" (EVar "miss") (EVar "guardMissName")))) (EApp (EVar "Some") (ETuple (EVar "p") (EVar "sc") (EVar "t") (EVar "els")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isBareBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isGuardsBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isGuardsBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isUnitLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isUnitLit" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LUnit")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isDelimitedBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDelimitedBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isHuggableArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHuggableArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EMatch" PWild PWild) () (EVar "True")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "appHugsLast" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "appHugsLast" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EBinOp "&&" (EApp (EVar "isHuggableArg") (EVar "lastArg")) (EApp (EApp (EVar "allList") (EVar "isSimpleArg")) (EApp (EVar "initList") (EVar "args"))))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "isSimpleArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSimpleArg" ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isHuggableArg") (EVar "e"))))
(DTypeSig false "isFillAtom" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFillAtom" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "ERef" PWild PWild) () (EVar "True")) (arm (PCon "EMethodRef" PWild) () (EVar "True")) (arm (PCon "EDictApp" PWild) () (EVar "True")) (arm (PCon "EUnOp" (PVar "op") (PVar "inner") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EVar "isFillAtom") (EVar "inner")))) (arm (POr (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild)) () (EVar "False"))))
(DTypeSig false "isFillable" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "isFillable" ((PVar "es")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "es")) (ELit (LInt 2))) (EApp (EApp (EVar "allList") (EVar "isFillAtom")) (EVar "es"))))
(DTypeSig false "collectionDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Doc"))))))
(DFunDef false "collectionDoc" ((PVar "open_") (PVar "close_") (PVar "loc") (PVar "es")) (EBlock (DoLet false false (PVar "forced") (EApp (EVar "literalForced") (EVar "loc"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "map") (EVar "exprPiece")) (EVar "es"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "forced")) (EApp (EVar "isFillable") (EVar "es"))) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EApp (EApp (EApp (EVar "filledDocs") (EVar "open_")) (EVar "close_")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))) (EVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (EVar "open_")) (EVar "close_")) (EVar "forced")) (EVar "ps"))))))
(DTypeSig false "startsWithMinus" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "startsWithMinus" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PVar "op") PWild PWild) () (EBinOp "==" (EVar "op") (ELit (LString "-")))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm PWild () (EVar "False"))))
(DTypeSig false "printExpr" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExpr" ((PVar "minPrec") (PVar "e")) (EIf (EBinOp "<" (EApp (EVar "exprPrec") (EVar "e")) (EVar "minPrec")) (EApp (EVar "parenDoc") (EVar "e")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))
(DTypeSig false "parenDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "parenDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "d") (EMatch (EApp (EVar "ifLetParts") (EVar "e")) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "group") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "bracketedWhenBroken" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "bracketedWhenBroken" ((PVar "d")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString "(")))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ")")))) (EVar "Nil"))))))
(DTypeSig false "doKeyword" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "doKeyword" ((PCon "True")) (ELit (LString "defer")))
(DFunDef false "doKeyword" ((PCon "False")) (ELit (LString "do")))
(DTypeSig false "printExprRaw" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printExprRaw" (PWild (PCon "ENumLit" (PVar "n") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EApp (EVar "intToString") (EVar "n")) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ERef" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodRef" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictApp" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "printAppSpine") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELet" PWild (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "e2")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "printELet") (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "e2")))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELetGroup" (PVar "bindings") (PVar "body")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EVar "letRecInDoc") (EVar "bindings")) (EVar "body")))))
(DFunDef false "printExprRaw" (PWild (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "printIf") (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EApp (EVar "printBinOp") (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf"))))
(DFunDef false "printExprRaw" (PWild (PCon "EUnOp" (PVar "op") (PVar "e") PWild)) (EIf (EBinOp "||" (EApp (EVar "startsWithMinus") (EVar "e")) (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "!"))) (EApp (EVar "isTightDerefArg") (EVar "e")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EApp (EVar "text") (EVar "f")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordCreate" (PVar "n") PWild (PVar "fs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "fieldAssignPiece")) (EVar "fs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "{ ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EVariantUpdate" (PVar "c") PWild (PVar "e") (PVar "fs"))) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "[|"))) (ELit (LString "|]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "["))) (ELit (LString "]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "mapKvPiece")) (EVar "kvs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "setElemPiece")) (EVar "es"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "("))) (ELit (LString ")"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "exprPiece")) (EVar "es"))))
(DFunDef false "printExprRaw" (PWild (PCon "EIndex" (PVar "e") (PVar "i"))) (EApp (EApp (EVar "Cat") (EApp (EVar "indexedDoc") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "i"))) (EApp (EVar "text") (ELit (LString "]")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EMatch" (PVar "sc") (PVar "arms"))) (EMatch (EApp (EVar "ifLetParts") (EApp (EApp (EVar "EMatch") (EVar "sc")) (EVar "arms"))) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "bracketedWhenBroken") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printMatch") (EVar "sc")) (EVar "arms")))))
(DFunDef false "printExprRaw" (PWild (PCon "EGuards" (PVar "arms"))) (EApp (EVar "printGuardArms") (EVar "arms")))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecBare" (PVar "op") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild))) (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (EBinOp "+" (EApp (EVar "binopPrec") (EVar "op")) (ELit (LInt 1))) (EApp (EVar "binopPrec") (EVar "op")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString " _)"))))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EAsPat" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EApp (EVar "printExpr") (EVar "precAtom")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EVar "map") (EApp (EVar "printExpr") (EVar "precTop"))) (EVar "es")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "printBlock") (EVar "stmts")))
(DFunDef false "printExprRaw" (PWild (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "doKeyword") (EVar "d")))) (EApp (EVar "printBlock") (EVar "stmts"))))
(DFunDef false "printExprRaw" (PWild (PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precAssign")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printExprRaw" (PWild (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " `")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "` ")))) (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "r")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\"")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "interpPartDoc")) (EVar "parts")))) (EApp (EVar "text") (ELit (LString "\""))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[|")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "|]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESlice" (PVar "e") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]")))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EVarAt" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EApp (EVar "Some") (EVar "l"))) (EVar "e")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EVar "loc")) (EVar "e")))
(DTypeSig false "indexedDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "indexedDoc" ((PVar "e")) (EIf (EApp (EVar "endsWithBrace") (EVar "e")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))))
(DTypeSig false "endsWithBrace" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsWithBrace" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordCreate" PWild PWild PWild) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild PWild) () (EVar "True")) (arm (PCon "ESetLit" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "updateBaseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "updateBaseDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "prec") (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" PWild PWild) () (EVar "precTop")) (arm PWild () (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "closedBefore") (EVar "e")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EVar "d") (EApp (EVar "text") (EApp (EVar "renderFlat") (EVar "d")))))))
(DTypeSig false "updatePieces" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Doc"))))))
(DFunDef false "updatePieces" ((PVar "headD") (PVar "loc") (PVar "base") (PVar "fs")) (EApp (EApp (EApp (EVar "bracedAfter") (EVar "headD")) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "fieldAssignPiece")) (EApp (EApp (EVar "dottedAssigns") (EVar "base")) (EVar "fs")))))
(DTypeSig false "dottedAssigns" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "FieldAssign")))))
(DFunDef false "dottedAssigns" ((PVar "base") (PVar "fs")) (ELetGroup ((lgb "dotted" (clause ((PAs "f" (PCon "FieldAssign" (PVar "k") (PVar "v")))) (EMatch (EVar "v") (arm (PCon "ERecordUpdate" (PVar "access") (PVar "inner") PWild) ((GBool (EApp (EApp (EVar "isPathThrough") (EVar "base")) (EVar "f")))) (EApp (EApp (EVar "map") (ELam ((PCon "FieldAssign" (PVar "step") (PVar "x"))) (EApp (EApp (EVar "FieldAssign") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "step"))) (ELit (LString "")))) (EVar "x")))) (EApp (EApp (EVar "dottedAssigns") (EVar "access")) (EVar "inner")))) (arm PWild () (EListLit (EVar "f"))))))) (EApp (EApp (EVar "flatMap") (EVar "dotted")) (EVar "fs"))))
(DTypeSig false "fieldAssignPiece" (TyFun (TyCon "FieldAssign") (TyCon "Piece")))
(DFunDef false "fieldAssignPiece" ((PCon "FieldAssign" (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "exprSpan") (EVar "v")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 4))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "v"))))))))))
(DTypeSig false "setElemPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "setElemPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))))))
(DTypeSig false "looserThanPipe" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "looserThanPipe" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (POr (PCon "ELam" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EBinOp" (PLit (LString ":=")) PWild PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "mapKvPiece" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Piece")))
(DFunDef false "mapKvPiece" ((PTuple (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "kvSpan") (ETuple (EVar "k") (EVar "v"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "mapKvDoc") (EVar "k")) (EVar "v")))))))
(DTypeSig false "mapKvDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "mapKvDoc" ((PVar "k") (PVar "v")) (EBlock (DoLet false false (PVar "kD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "k"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "kD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "v")))))))
(DTypeSig false "interpPartDoc" (TyFun (TyCon "InterpPart") (TyCon "Doc")))
(DFunDef false "interpPartDoc" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "stringEscaped") (EVar "s"))))
(DFunDef false "interpPartDoc" ((PCon "InterpExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "inHoleRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "True"))) (DoLet false false (PVar "printed") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (DoLet false false (PVar "d") (EIf (EVar "saved") (EVar "printed") (EApp (EVar "flatDoc") (EVar "printed")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\\{")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString "}"))))))))
(DTypeSig false "stringEscaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringEscaped" ((PVar "s")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hiddenInSource")) (EApp (EVar "stringToChars") (EVar "s")))))
(DTypeSig false "sepBody" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "sepBody" ((PVar "sep") (PVar "body")) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "False")) (EVar "sep")) (EVar "body")))
(DTypeSig false "sepBodyAt" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyAt" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "sepBodyDoc") (EVar "sameLine")) (EVar "sep")) (EVar "body")))))
(DTypeSig false "sepBodyDoc" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyDoc" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EIf (EApp (EVar "isGuardsBody") (EVar "body")) (EApp (EVar "printExprBody") (EVar "body")) (EIf (EApp (EVar "isBareBlock") (EVar "body")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "printExprBody") (EVar "body"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "body")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "body")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "printExprBody") (EVar "body"))) (DoExpr (EIf (EVar "sameLine") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b")) (EApp (EApp (EVar "Alt") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "b")))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (DoLet false false (PVar "leading") (EIf (EBinOp ">" (EVar "s") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "leading")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body")))))))) (EIf (EBinOp "||" (EApp (EVar "isDelimitedBody") (EVar "body")) (EApp (EVar "appHugsLast") (EVar "body"))) (EApp (EApp (EVar "Hang") (EVar "sep")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (EIf (EVar "sameLine") (EBlock (DoLet false false (PVar "solo") (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (DoLet false false (PVar "flat") (EApp (EVar "flatDoc") (EVar "solo"))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EVar "flat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "solo"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "flat"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "commentAbove" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "commentAbove" ((PVar "e")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "e")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef"))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EApp (EVar "pendingWithin") (ELit (LInt 0))) (EBinOp "-" (EVar "s") (ELit (LInt 1))))))))
(DTypeSig false "printExprBody" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printExprBody" ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DTypeSig false "stmtPiece" (TyFun (TyCon "DoStmt") (TyCon "Piece")))
(DFunDef false "stmtPiece" ((PVar "st")) (EMatch (EApp (EVar "stmtSpan") (EVar "st")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 1))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "printDoStmt") (EVar "st")))))))))
(DTypeSig false "printBlock" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Doc")))
(DFunDef false "printBlock" ((PVar "stmts")) (EApp (EVar "printBlockPieces") (EApp (EApp (EVar "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DTypeSig false "printBlockPieces" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "printBlockPieces" ((PVar "pieces")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "pieces")))))
(DTypeSig false "letBlockPieces" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letBlockPieces" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "letBlockPieces") (EVar "e")))
(DFunDef false "letBlockPieces" ((PCon "EBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DFunDef false "letBlockPieces" ((PCon "ELet" (PVar "site") (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "stmtPiece") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "site"))) (EVar "$sec$s")))) (EApp (EVar "letBlockPieces") (EVar "body"))))
(DFunDef false "letBlockPieces" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letRecPieces") (EVar "binds"))) (ELam ((PVar "heads")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letBlockPieces") (EVar "body"))) (ELam ((PVar "rest")) (EApp (EVar "pure") (EBinOp "++" (EVar "heads") (EVar "rest"))))))))
(DFunDef false "letBlockPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letRecPieces" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "letRecPieces" ((PCons (PCon "LetBind" (PVar "name") (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EVar "letRecPiece") (EVar "name")) (EVar "pats")) (EVar "rhs")) (EVar "$sec$s")))) (EApp (EVar "letRecPieces") (EVar "rest"))))
(DFunDef false "letRecPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPiece" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "letRecPiece" ((PVar "name") (PVar "pats") (PVar "rhs")) (EMatch (EApp (EVar "exprSpan") (EVar "rhs")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))))))
(DTypeSig false "groupLetKeyword" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "groupLetKeyword" ((PVar "pats") (PVar "rhs")) (EMatch (ETuple (EVar "pats") (EApp (EVar "unwrapLams") (EVar "rhs"))) (arm (PTuple (PList) (PTuple (PList) PWild)) () (EApp (EVar "text") (ELit (LString "let ")))) (arm PWild () (EApp (EVar "text") (ELit (LString "let rec "))))))
(DTypeSig false "printDoStmt" (TyFun (TyCon "DoStmt") (TyCon "Doc")))
(DFunDef false "printDoStmt" ((PCon "DoBind" (PVar "pat") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EVar "printExprBody") (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "printExprBody") (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "False") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "letBindingDoc") (EVar "pat")) (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "True") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "printDoLetRec") (EVar "isMut")) (EVar "pat")) (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))
(DTypeSig false "printLetBinderPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printLetBinderPat" ((PVar "pat")) (EIf (EApp (EVar "letBinderNeedsParens") (EVar "pat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "pat"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPat") (EVar "pat"))))
(DTypeSig false "letBinderNeedsParens" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "letBinderNeedsParens" ((PCon "PAs" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLit" (PCon "LByte" PWild))) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PRng" (PCon "LByte" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "letBinderNeedsParens") (EVar "p")))
(DFunDef false "letBinderNeedsParens" (PWild) (EVar "False"))
(DTypeSig false "printDoLetRec" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))) (arm (PTuple (PVar "args") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args"))))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PVar "pat") (PVar "rhs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))
(DTypeSig false "printELet" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))))
(DFunDef false "printELet" ((PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs") (PVar "e2")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) PWild) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "let rec ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (EVar "rhs")) (EVar "e2"))) (arm (PTuple (PVar "args") (PVar "body")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args")))))) (DoExpr (EApp (EApp (EApp (EVar "letInDoc") (EVar "headD")) (EVar "body")) (EVar "e2")))))))
(DFunDef false "printELet" (PWild (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e1")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EVar "annotSuffixDoc") (EVar "ty"))))) (EVar "inner")) (EVar "e2"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EVar "printLetBinderPat") (EVar "pat")))) (EVar "e1")) (EVar "e2")))))
(DTypeSig false "letAnnotRhs" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyCon "Expr"))))))
(DFunDef false "letAnnotRhs" ((PCon "PVar" PWild PWild PWild) (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (EApp (EVar "Some") (ETuple (EVar "ty") (EVar "inner")))) (arm PWild () (EVar "None"))))
(DFunDef false "letAnnotRhs" (PWild PWild) (EVar "None"))
(DTypeSig false "letBindingDoc" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letBindingDoc" ((PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "annotSuffixDoc") (EVar "ty"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "inner"))))) (arm (PCon "None") () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))))
(DTypeSig false "annotSuffixDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "annotSuffixDoc" ((PVar "ty")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ty"))))
(DTypeSig false "letInDoc" (TyFun (TyCon "Doc") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "letInDoc" ((PVar "headD") (PVar "rhs") (PVar "e2")) (EBlock (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "soloDoc") (EVar "e2")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "e2"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "bodyD")))))))))))
(DTypeSig false "closedBefore" (TyFun (TyCon "Expr") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "closedBefore" ((PVar "e") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "docHasHardline") (EVar "d")) (EApp (EVar "endsInLayoutBlock") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EApp (EVar "endsIndentedWhenBroken") (EVar "e")) (EApp (EVar "bracketedWhenBroken") (EVar "d")) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "endsIndentedWhenBroken" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsIndentedWhenBroken" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "body")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "r")))) (arm PWild () (EVar "False"))))
(DTypeSig false "unwrapLams" (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "unwrapLams" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" (PList (PVar "pat")) (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "inner")) (EApp (EVar "unwrapLams") (EVar "body"))) (DoExpr (ETuple (EBinOp "::" (EVar "pat") (EVar "pats")) (EVar "inner"))))) (arm PWild () (ETuple (EListLit) (EVar "e")))))
(DTypeSig false "letRecInDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letRecInDoc" ((PVar "binds") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "printExprBody") (EVar "body"))) (clause ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))) (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "inner"))))))))))) (arm PWild () (EVar "inner")))))))) (EApp (EVar "go") (EVar "binds"))))
(DTypeSig false "printIf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printIf" ((PVar "c") (PVar "t") (PVar "els")) (EApp (EVar "group") (EApp (EApp (EApp (EVar "ifLadder") (EVar "c")) (EVar "t")) (EVar "els"))))
(DTypeSig false "ifLadder" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "ifLadder" ((PVar "c") (PVar "t") (PVar "els")) (EBlock (DoLet false false (PVar "condD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "c"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "printExprBody") (EVar "beforeElseDoc"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoLet false false (PVar "elseD") (EApp (EVar "ifElsePart") (EVar "els"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if ")))) (EApp (EApp (EVar "Cat") (EVar "condD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EVar "elseD"))))))))
(DTypeSig false "ifLetDoc" (TyFun (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")) (TyCon "Doc")))
(DFunDef false "ifLetDoc" ((PTuple (PVar "p") (PVar "sc") (PVar "t") (PVar "els"))) (EBlock (DoLet false false (PVar "scD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "sc"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "danglesElse") (EVar "t")) (EVar "parenDoc") (EVar "printExprBody"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))))))))))
(DTypeSig false "ifElsePart" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "ifElsePart" ((PVar "els")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "Nil") (EIf (EVar "otherwise") (EMatch (EApp (EVar "stripLocE") (EVar "els")) (arm (PCon "EIf" (PVar "c2") (PVar "t2") (PVar "e2")) () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "else ")))) (EApp (EApp (EApp (EVar "ifLadder") (EVar "c2")) (EVar "t2")) (EVar "e2"))))) (arm PWild () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ifBranch" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "ifBranch" ((PVar "kw") (PVar "b")) (EApp (EApp (EApp (EVar "ifBranchOf") (EVar "kw")) (EVar "b")) (EVar "printExprBody")))
(DTypeSig false "ifBranchOf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchOf" ((PVar "kw") (PVar "b") (PVar "print")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchDoc") (EVar "kw")) (EVar "b")) (EVar "print")))))
(DTypeSig false "ifBranchDoc" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchDoc" ((PVar "kw") (PVar "b") (PVar "print")) (EIf (EApp (EVar "isBareBlock") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "printExprBody") (EVar "b"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "b")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "b")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printExprBody") (EVar "b")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "b")) (ELam (PWild) (EApp (EVar "print") (EVar "b"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "beforeElseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "beforeElseDoc" ((PVar "b")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "printExprBody") (EVar "b"))) (DoExpr (EIf (EApp (EVar "danglesElse") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString "("))))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString ")")))))) (EVar "d")))))
(DTypeSig false "danglesElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "danglesElse" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild (PVar "els")) () (EBinOp "||" (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "danglesElse") (EVar "els")))) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "danglesElse") (EVar "r"))) (arm PWild () (EVar "False"))))
(DTypeSig false "printMatch" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc"))))
(DFunDef false "printMatch" ((PVar "sc") (PVar "arms")) (EBlock (DoLet false false (PCon "Span" (PVar "s") PWild (PVar "en") PWild) (EApp (EVar "exprSpan") (EVar "sc"))) (DoLet false false (PVar "mk") (ELam (PWild) (EApp (EVar "matchScrutineeDoc") (EVar "sc")))) (DoLet false false (PVar "scD") (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EApp (EApp (EVar "withinBrackets") (EVar "en")) (EVar "mk")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "withBound") (EVar "s")) (EVar "mk")))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "match ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EVar "printMatchArms") (EVar "arms")))))))
(DTypeSig false "matchScrutineeDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "matchScrutineeDoc" ((PVar "sc")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "sc"))) (DoLet false false (PVar "wrapped") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")")))))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "exprPrec") (EVar "sc")) (EVar "precAtom")) (EVar "d") (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EIf (EApp (EVar "appHugsLast") (EVar "sc")) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped")) (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EVar "d") (EVar "wrapped"))) (EBlock (DoLet false false (PVar "flat") (EApp (EVar "renderFlat") (EVar "d"))) (DoExpr (EIf (EApp (EVar "hugsPerLineLiteral") (EVar "sc")) (EApp (EApp (EApp (EVar "AltBelow") (EBinOp "+" (EApp (EVar "stringLength") (ELit (LString "match "))) (EApp (EVar "stringLength") (EVar "flat")))) (EApp (EVar "text") (EVar "flat"))) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped"))) (EApp (EApp (EVar "Alt") (EApp (EVar "text") (EVar "flat"))) (EVar "wrapped"))))))))))
(DTypeSig false "hugsPerLineLiteral" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hugsPerLineLiteral" ((PVar "e")) (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EVar "any") (EVar "breaksPerLine")) (EApp (EVar "last") (EVar "args")))))))
(DTypeSig false "breaksPerLine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "breaksPerLine" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "EArrayLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "ETuple" (PVar "es")) () (EApp (EVar "several") (EVar "es"))) (arm (PCon "ERecordCreate" PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "ERecordUpdate" PWild (PVar "fs") PWild) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EVariantUpdate" PWild PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EMapLit" PWild (PVar "kvs")) () (EApp (EVar "isNonEmptyL") (EVar "kvs"))) (arm (PCon "ESetLit" PWild (PVar "es")) () (EApp (EVar "isNonEmptyL") (EVar "es"))) (arm PWild () (EVar "False"))))
(DTypeSig false "severalPerLine" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "severalPerLine" ((PVar "es")) (EBinOp "&&" (EApp (EVar "several") (EVar "es")) (EApp (EVar "not") (EApp (EVar "isFillable") (EVar "es")))))
(DTypeSig false "several" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "several" ((PCons PWild (PCons PWild PWild))) (EVar "True"))
(DFunDef false "several" (PWild) (EVar "False"))
(DTypeSig false "docHasHardline" (TyFun (TyCon "Doc") (TyCon "Bool")))
(DFunDef false "docHasHardline" ((PCon "Hardline")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "BlankLine")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "LineComment" PWild)) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "Cat" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "docHasHardline") (EVar "a")) (EApp (EVar "docHasHardline") (EVar "b"))))
(DFunDef false "docHasHardline" ((PCon "Nest" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Group" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "docHasHardline") (EVar "b")))
(DFunDef false "docHasHardline" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Whole" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Hang" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Fill" PWild (PVar "ds"))) (EApp (EApp (EVar "any") (EVar "docHasHardline")) (EVar "ds")))
(DFunDef false "docHasHardline" ((POr (PCon "Nil") (PCon "Text" PWild) (PCon "Line") (PCon "Softline"))) (EVar "False"))
(DTypeSig false "armPiece" (TyFun (TyCon "Arm") (TyCon "Piece")))
(DFunDef false "armPiece" ((PVar "arm")) (EMatch (EApp (EVar "armSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 0))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "matchArmDoc") (EVar "arm")))))))))
(DTypeSig false "unitStartsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "unitStartsRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setUnitStarts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setUnitStarts" ((PVar "ps")) (EApp (EApp (EVar "$setRef") (EVar "unitStartsRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpUnit")) (EVar "ps")))))
(DTypeSig false "cmpUnit" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpUnit" ((PTuple (PVar "k1") (PVar "l1") (PVar "c1")) (PTuple (PVar "k2") (PVar "l2") (PVar "c2"))) (EIf (EBinOp "/=" (EVar "k1") (EVar "k2")) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")) (EApp (EApp (EVar "cmpPos") (ETuple (EVar "l1") (EVar "c1"))) (ETuple (EVar "l2") (EVar "c2")))))
(DTypeSig false "unitUpperBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "unitUpperBound" ((PVar "arr") (PTuple (PVar "kind") (PVar "line") (PVar "col"))) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "k") (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "k") (EVar "kind")) (EBinOp "&&" (EBinOp "==" (EVar "k") (EVar "kind")) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<=" (EVar "c") (EVar "col")))))))) (EVar "arr")))
(DTypeSig false "unitStartAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitStartAt" ((PVar "kind") (PVar "line") (PVar "col")) (EIf (EBinOp "==" (EVar "line") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EVar "col")))) (DoExpr (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col"))))))))))
(DTypeSig false "unitEndAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitEndAfter" ((PVar "kind") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EBinOp "-" (EVar "col") (ELit (LInt 1)))))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col")))))))))
(DTypeSig false "printMatchArms" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc")))
(DFunDef false "printMatchArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EVar "map") (EVar "armPiece")) (EVar "arms"))))))
(DTypeSig false "matchArmDoc" (TyFun (TyCon "Arm") (TyCon "Doc")))
(DFunDef false "matchArmDoc" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "guardsD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "matchGuardsDoc") (EVar "guards"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "printPatArm") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EVar "guardsD")) (EApp (EVar "armBodyDoc") (EVar "body")))))))
(DTypeSig false "armBodyDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "armBodyDoc" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "whereArmDoc") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body")))))
(DTypeSig false "whereArmDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "whereArmDoc" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "bodyD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "inner"))))) (DoExpr (EMatch (EApp (EVar "exprSpan") (EVar "inner")) (arm (PCon "Span" PWild PWild (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec"))))) (DoLet false false (PVar "headD") (EIf (EApp (EVar "not") (EApp (EVar "docHasHardline") (EVar "bodyD"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString " => ")) (EApp (EVar "renderFlat") (EVar "bodyD")))) (EIf (EApp (EVar "endsInLayoutBlock") (EVar "inner")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => (")))) (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EVar "bodyD"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))))
(DTypeSig false "endsInLayoutBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsInLayoutBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EIf" PWild (PVar "t") (PVar "els")) () (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "endsInLayoutBlock") (EVar "t")) (EApp (EVar "endsInLayoutBlock") (EVar "els")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "r"))) (arm (POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EApp" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EStringInterp" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild)) () (EVar "False"))))
(DTypeSig false "matchGuardsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Doc")))
(DFunDef false "matchGuardsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "matchGuardsDoc" ((PVar "guards")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " if ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "guardDoc")) (EVar "guards")))))
(DTypeSig false "guardDoc" (TyFun (TyCon "Guard") (TyCon "Doc")))
(DFunDef false "guardDoc" ((PCon "GBool" (PVar "g"))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))
(DFunDef false "guardDoc" ((PCon "GBind" (PVar "gp") (PVar "g"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "gp"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))))
(DTypeSig false "condExprDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "condExprDoc" ((PVar "c")) (EMatch (EApp (EVar "stripLocE") (EVar "c")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EIf" PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELet" PWild PWild PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELetGroup" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EAnnot" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EDo" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELam" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm PWild () (EApp (EApp (EVar "closedBefore") (EVar "c")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "c"))))))
(DTypeSig false "guardArmPiece" (TyFun (TyCon "GuardArm") (TyCon "Piece")))
(DFunDef false "guardArmPiece" ((PVar "arm")) (EMatch (EApp (EVar "guardArmSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "guardArmDoc") (EVar "arm")))))))
(DTypeSig false "printGuardArms" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Doc")))
(DFunDef false "printGuardArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EVar "map") (EVar "guardArmPiece")) (EVar "arms"))))))
(DTypeSig false "guardArmDoc" (TyFun (TyCon "GuardArm") (TyCon "Doc")))
(DFunDef false "guardArmDoc" ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "hd") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "guardDoc")) (EVar "guards"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "hd")) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))
(DTypeSig false "printBinOp" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printBinOp" ((PVar "e")) (EBlock (DoLet false false (PVar "op") (EApp (EVar "topOp") (EVar "e"))) (DoLet false false (PVar "prec") (EApp (EVar "binopPrec") (EVar "op"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precAssign") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "sepBody") (ELit (LString " :="))) (EVar "r")))) (arm PWild () (EVar "Nil"))) (EBlock (DoLet false false (PVar "ra") (EApp (EVar "isRightAssoc") (EVar "op"))) (DoLet false false (PVar "headPrec") (EIf (EVar "ra") (EBinOp "+" (EVar "prec") (ELit (LInt 1))) (EVar "prec"))) (DoLet false false (PVar "rightPrec") (EBinOp "+" (EVar "prec") (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PVar "rights")) () (EBlock (DoLet false false (PVar "headPiece") (EMatch (EApp (EVar "exprSpan") (EVar "head")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printOperand") (EVar "headPrec")) (EVar "head"))))))) (DoLet false false (PVar "ps") (EBinOp "::" (EVar "headPiece") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "rightPiece") (EVar "rightPrec")) (EVar "r")))) (EVar "rights")))) (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "joinLine") (EVar "outs"))))))))))))))
(DTypeSig false "topOp" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "topOp" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EVar "op")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "rightPiece" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "Expr")) (TyCon "Piece"))))
(DFunDef false "rightPiece" ((PVar "rightPrec") (PTuple (PVar "o") (PVar "r"))) (EMatch (EApp (EVar "exprSpan") (EVar "r")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "o"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "printOperand") (EVar "rightPrec")) (EVar "r")))))))))
(DTypeSig false "printOperand" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printOperand" ((PVar "prec") (PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))
(DTypeSig false "collectChain" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))))))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EIf (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EVar "acc")) (EVar "e")) (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EIf (EBinOp "/=" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (ETuple (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf")) (EVar "acc")) (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (ETuple (EVar "l") (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EBinOp "::" (ETuple (EVar "op") (EVar "r")) (EVar "acc"))) (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "collectChain" (PWild (PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig false "rightSpine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr")))))))
(DFunDef false "rightSpine" ((PVar "prec") (PVar "opBefore") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") (PVar "l2") (PVar "r2") PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EVar "isRightAssoc") (EVar "op"))) (EBinOp "::" (ETuple (EVar "opBefore") (EVar "l2")) (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r2"))) (EListLit (ETuple (EVar "opBefore") (EVar "e"))))) (arm PWild () (EListLit (ETuple (EVar "opBefore") (EVar "e"))))))
(DTypeSig false "printAppSpine" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printAppSpine" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PList)) () (EApp (EApp (EVar "printExpr") (EVar "precApp")) (EVar "head"))) (arm (PTuple (PVar "head") (PVar "args")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "head"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EBlock (DoLet false false (PVar "initOuts") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EApp (EVar "initList") (EVar "args"))))) (DoLet false false (PVar "initDocs") (EApp (EApp (EVar "map") (EVar "pieceOutDoc")) (EVar "initOuts"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EMatch (EApp (EApp (EApp (EVar "lastArgDocs") (EVar "head")) (EApp (EApp (EVar "argBefore") (EVar "head")) (EVar "args"))) (EVar "lastArg")) (arm (PTuple (PVar "openD") (PVar "closedD")) () (EBlock (DoLet false false (PVar "explode") (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EBinOp "++" (EVar "initDocs") (EListLit (EVar "closedD")))))))) (DoLet false false (PVar "hug") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "Whole") (EVar "d"))))) (EVar "initDocs")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "openD"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Alt") (EVar "hug")) (EVar "explode")))))))) (arm (PCon "None") () (EVar "headD"))))) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EApp (EApp (EVar "map") (EVar "pieceOutDoc")) (EVar "outs"))))))))))))))
(DTypeSig false "argLines" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "argLines" ((PVar "head") (PVar "args") (PVar "docs")) (ELetGroup ((lgb "freeLines" (clause () (EUnOp "!" (EVar "bracketedRef")))) (lgb "tight" (clause ((PVar "arg")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "freeLines")) (EApp (EVar "isTightNegLitArg") (EVar "arg"))) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))))) (lgb "argLine" (clause ((PVar "arg") (PVar "d")) (EApp (EApp (EVar "Cat") (EIf (EApp (EVar "tight") (EVar "arg")) (EApp (EVar "text") (ELit (LString " "))) (EVar "Line"))) (EVar "d"))))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "zipWith") (EVar "argLine")) (EVar "args")) (EVar "docs")))))
(DTypeSig false "argBefore" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "argBefore" ((PVar "head") (PVar "args")) (EApp (EApp (EVar "optionOr") (EVar "head")) (EApp (EVar "last") (EApp (EVar "initList") (EVar "args")))))
(DTypeSig false "lastArgDocs" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "Doc") (TyCon "Doc"))))))
(DFunDef false "lastArgDocs" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "stripLocE") (EVar "arg")) (arm (PCon "ELam" (PVar "pats") (PVar "body")) () (EBlock (DoLet false false (PVar "patsD") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (DoLet false false (PVar "bodyPart") (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))) (DoLet false false (PVar "openD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "openBody") (EVar "bodyPart"))) (EApp (EVar "text") (ELit (LString ")"))))))) (DoLet false false (PVar "closedD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EVar "bodyPart")) (EApp (EVar "text") (ELit (LString ")"))))))) (DoExpr (ETuple (EVar "openD") (EVar "closedD"))))) (arm PWild () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg"))) (DoExpr (ETuple (EApp (EVar "openDoc") (EVar "d")) (EVar "d")))))))
(DTypeSig false "openBody" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openBody" ((PCon "Cat" (PVar "s") (PCon "Group" (PVar "g")))) (EApp (EApp (EVar "Cat") (EVar "s")) (EVar "g")))
(DFunDef false "openBody" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")))
(DFunDef false "openBody" ((PVar "d")) (EVar "d"))
(DTypeSig false "openDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openDoc" ((PCon "Group" (PVar "d"))) (EVar "d"))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PCon "Group" (PVar "d")) (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PVar "d") (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PVar "d")) (EVar "d"))
(DTypeSig false "argPieceAt" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "argPieceAt" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "exprSpan") (EVar "arg")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg")))))))
(DTypeSig false "argPiecesIndexed" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "argPiecesIndexed" ((PVar "head") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "before") (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "argPieceAt") (EVar "head")) (EVar "before")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "a")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "head")) (EVar "args"))))
(DTypeSig false "appArgDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "appArgDoc" ((PVar "head") (PVar "before") (PVar "x")) (EIf (EApp (EApp (EVar "ctorArgNeedsParens") (EVar "before")) (EVar "x")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "x"))) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EBinOp "&&" (EApp (EVar "isTightNegLitArg") (EVar "x")) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EIf (EApp (EVar "isTightDerefArg") (EVar "x")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "x"))))))
(DTypeSig false "ctorArgNeedsParens" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "ctorArgNeedsParens" ((PVar "before") (PVar "arg")) (EBinOp "&&" (EApp (EVar "isBareCtorHead") (EVar "before")) (EApp (EVar "isBraceGlueArg") (EVar "arg"))))
(DTypeSig false "isBareCtorHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareCtorHead" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "c")) () (EApp (EVar "isCtorLikeName") (EVar "c"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isCtorLikeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorLikeName" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig false "isBraceGlueArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBraceGlueArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isTightDerefArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightDerefArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PLit (LString "!")) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isTightNegLitArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightNegLitArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm PWild () (EVar "False"))))
(DTypeSig false "headIsNumericHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "headIsNumericHead" ((PCon "ENumLit" PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LU64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LI64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" (PWild) (EVar "False"))
(DTypeSig false "collectApp" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "collectApp" ((PVar "acc") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "collectApp") (EBinOp "::" (EVar "x") (EVar "acc"))) (EVar "f")))
(DFunDef false "collectApp" ((PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "collectApp") (EVar "acc")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectApp" ((PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig false "printDefRhs" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printDefRhs" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "EGuards" (PVar "arms")) () (EApp (EVar "printGuardArms") (EVar "arms"))) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "printWhere") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))
(DTypeSig false "printWhere" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printWhere" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "whereLine") (EApp (EApp (EVar "whereKeywordLine") (EVar "binds")) (EVar "inner"))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "withBound") (EVar "whereLine")) (ELam (PWild) (EIf (EApp (EVar "isGuardsBody") (EVar "inner")) (EApp (EVar "printGuardArms") (EApp (EVar "guardArmsOf") (EVar "inner"))) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "True")) (ELit (LString " ="))) (EVar "inner")))))) (DoLet false false (PVar "above") (EIf (EBinOp ">" (EVar "whereLine") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "whereLine")) (EListLit))) (DoLet false false (PVar "aboveD") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "above")))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "aboveD")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "where")))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))
(DTypeSig false "whereKeywordLine" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Int"))))
(DFunDef false "whereKeywordLine" ((PCons (PCon "LetBind" PWild (PCons (PVar "clause") PWild) PWild PWild) PWild) (PVar "inner")) (EMatch (ETuple (EApp (EVar "clauseSpan") (EVar "clause")) (EApp (EVar "exprSpan") (EVar "inner"))) (arm (PTuple (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) (PCon "Span" PWild PWild (PVar "bodyEnd") PWild)) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "first") (PVar "firstCol")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 5))) (EVar "first")) (EVar "firstCol")) (arm (PTuple (PVar "line") (PVar "col")) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "first")) (EBinOp "==" (EVar "col") (EVar "firstCol")))) (EBinOp "<" (EVar "line") (EVar "bodyEnd"))) (ELit (LInt 0)) (EVar "line")))))))))
(DFunDef false "whereKeywordLine" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "guardArmsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsOf" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" (PVar "arms")) () (EVar "arms")) (arm PWild () (EListLit))))
(DTypeSig false "letGroupClauses" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupClauses" ((PVar "bindings")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EVar "clausePieces") (EVar "bindings"))))))
(DTypeSig false "clausePieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Piece"))))
(DFunDef false "clausePieces" ((PList)) (EListLit))
(DFunDef false "clausePieces" ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "clausePiece") (EVar "name")) (EVar "c")))) (EVar "clauses")) (EApp (EVar "clausePieces") (EVar "rest"))))
(DTypeSig false "clausePiece" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Piece"))))
(DFunDef false "clausePiece" ((PVar "name") (PCon "FunClause" (PVar "pats") (PVar "rhs"))) (EMatch (EApp (EVar "clauseSpan") (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "rhs"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "rhs"))))))))))
(DTypeSig false "printUsePath" (TyFun (TyCon "UsePath") (TyFun (TyCon "Bool") (TyCon "Doc"))))
(DFunDef false "printUsePath" ((PCon "UseName" (PVar "names")) PWild) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names"))))
(DFunDef false "printUsePath" ((PCon "UseGroup" (PVar "names") (PVar "members")) (PVar "forced")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "pieceAt") (EApp (EVar "useMemberLoc") (EVar "m"))) (ELam (PWild) (EApp (EVar "useMemberDoc") (EVar "m")))))) (EVar "members"))) (DoLet false false (PVar "close") (EBinOp "-" (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))) (ELit (LInt 1)))) (DoLet false false (PVar "body") (EIf (EBinOp "||" (EVar "forced") (EApp (EVar "anyCommented") (EVar "pieces"))) (EApp (EApp (EVar "withinBrackets") (EVar "close")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "{"))) (ELit (LString "}"))) (EVar "forced")) (EVar "pieces")))) (EApp (EApp (EApp (EVar "filledDocs") (ELit (LString "{"))) (ELit (LString "}"))) (EApp (EApp (EVar "map") (EVar "useMemberDoc")) (EVar "members"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EVar "body"))))))
(DFunDef false "printUsePath" ((PCon "UseWild" (PVar "names")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EVar "text") (ELit (LString ".*")))))
(DFunDef false "printUsePath" ((PCon "UseAlias" (PVar "names") (PVar "alias")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " as ")))) (EApp (EVar "text") (EVar "alias")))))
(DTypeSig false "pieceAt" (TyFun (TyCon "Loc") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Piece"))))
(DFunDef false "pieceAt" ((PCon "Loc" PWild (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) (PVar "doc")) (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "doc")))
(DTypeSig false "useMemberDoc" (TyFun (TyCon "UseMember") (TyCon "Doc")))
(DFunDef false "useMemberDoc" ((PCon "UseMember" (PVar "n") (PVar "allCtors") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "base") (EIf (EVar "allCtors") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "text") (ELit (LString "(..)")))) (EApp (EVar "text") (EVar "n")))) (DoExpr (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "Cat") (EVar "base")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))) (arm (PCon "None") () (EVar "base"))))))
(DTypeSig false "printVariant" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyCon "Doc"))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys"))))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EVar "binders")) (EVar "fields")) (EVar "nameOmitted")) (EListLit)))
(DTypeSig false "bindersDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Doc")))
(DFunDef false "bindersDoc" ((PList)) (EVar "Nil"))
(DFunDef false "bindersDoc" ((PVar "binders")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EApp (EVar "ctorBindersSurface") (EVar "binders")))))
(DTypeSig false "padBindersP" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBindersP" ((PList) PWild) (EListLit))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit))))
(DTypeSig false "recordVariantDoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))))
(DFunDef false "recordVariantDoc" ((PVar "name") (PVar "binders") (PVar "fields") (PVar "nameOmitted") (PVar "derives")) (EBlock (DoLet false false (PVar "namePart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString "{"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {"))))))) (DoLet false false (PVar "sep") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Line"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "namePart")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EVar "sep")) (EApp (EApp (EVar "map") (EVar "fieldTyDoc")) (EVar "fields")))) (EVar "trailingCommaDoc"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "}")))) (EApp (EVar "derivesInline") (EVar "derives"))))))))))
(DTypeSig false "fieldTyDoc" (TyFun (TyCon "Field") (TyCon "Doc")))
(DFunDef false "fieldTyDoc" ((PCon "Field" (PVar "fn") (PVar "ft"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "fn"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ft")))))
(DTypeSig true "printNamedFieldData" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyCon "Bool") (TyCon "Doc"))))))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PList (PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PVar "binders")) (PVar "derives") (PVar "derivesOwnLine")) (EBlock (DoLet false false (PVar "eqPart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString " = {"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "cname"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {")))))))) (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EVar "eqPart"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "fieldTyDoc") (EVar "f"))) (EApp (EVar "text") (ELit (LString ","))))))) (EVar "fields"))))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "}")))))) (DoLet false false (PVar "derivesD") (EIf (EBinOp "&&" (EVar "derivesOwnLine") (EApp (EVar "isNonEmptyL") (EVar "derives"))) (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))) (EApp (EVar "derivesInline") (EVar "derives")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EVar "derivesD")))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") PWild) (EApp (EVar "printDecl") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dDataUnresolved") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives"))))
(DTypeSig false "tyParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Doc"))))
(DFunDef false "tyParamsDoc" ((PVar "params") (PVar "kinds")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "w"))))) (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds")))))
(DTypeSig false "printDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "printDerives" ((PList)) (EVar "Nil"))
(DFunDef false "printDerives" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "deriving (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "deriveRefName")) (EVar "derives"))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "visPrefix" (TyFun (TyCon "DataVis") (TyCon "Doc")))
(DFunDef false "visPrefix" ((PCon "VisPublic")) (EApp (EVar "text") (ELit (LString "public export "))))
(DFunDef false "visPrefix" ((PCon "VisAbstract")) (EApp (EVar "text") (ELit (LString "export "))))
(DFunDef false "visPrefix" ((PCon "VisPrivate")) (EVar "Nil"))
(DTypeSig false "dataBodyDoc" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))
(DFunDef false "dataBodyDoc" ((PVar "vs0") (PVar "arg10") (PVar "derives")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EVar "derivesInline") (EVar "derives"))) (clause ((PList (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PList))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EListLit)) (EVar "fields")) (EVar "nameOmitted")) (EVar "derives")))) (clause ((PList (PVar "v")) (PList (PVar "b"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))) (clause ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " "))))) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "vb")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " | "))))) (EApp (EApp (EVar "printVariant") (EApp (EVar "snd") (EVar "vb"))) (EApp (EVar "fst") (EVar "vb")))))) (EApp (EApp (EVar "zipL") (EVar "vs")) (EVar "bs"))))) (EApp (EVar "derivesLineOrInline") (EVar "derives")))))))) (clause ((PVar "vs") (PList)) (EApp (EApp (EVar "go") (EVar "vs")) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (EApp (EApp (EVar "go") (EVar "vs0")) (EVar "arg10"))))
(DTypeSig false "derivesInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig false "derivesLineOrInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesLineOrInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesLineOrInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig true "printDataDeclCommented" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc"))))))))))
(DFunDef false "printDataDeclCommented" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") (PVar "vcomments")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "variantDocs") (EApp (EApp (EApp (EVar "dataVariantDocsCommented") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "vcomments"))) (DoLet false false (PVar "deriveDoc") (EIf (EApp (EVar "isEmptyL") (EVar "derives")) (EVar "Nil") (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "variantDocs")) (EVar "deriveDoc")))))))
(DTypeSig false "commentLinesDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "commentLinesDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "trailingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "trailingCommentsDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "  ")))) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "variantCommentedDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Doc")))))
(DFunDef false "variantCommentedDoc" ((PVar "binders") (PVar "v") (PTuple (PVar "leading") (PVar "trailing"))) (EApp (EApp (EVar "Cat") (EApp (EVar "commentLinesDoc") (EVar "leading"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printVariant") (EVar "binders")) (EVar "v"))) (EApp (EVar "trailingCommentsDoc") (EVar "trailing")))))))
(DTypeSig false "dataVariantDocsCommented" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc")))))
(DFunDef false "dataVariantDocsCommented" ((PList) PWild PWild) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" (PWild PWild (PList)) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" ((PCons (PVar "v") (PVar "vs")) (PVar "binders") (PCons (PVar "vc") (PVar "vcs"))) (EBlock (DoLet false false (PTuple (PVar "b") (PVar "bs")) (EMatch (EVar "binders") (arm (PCons (PVar "b0") (PVar "rest")) () (ETuple (EVar "b0") (EVar "rest"))) (arm (PList) () (ETuple (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc"))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs")))))))))
(DTypeSig false "map2VariantComment" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Doc"))))))
(DFunDef false "map2VariantComment" ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs")) (PCons (PVar "vc") (PVar "vcs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc")) (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs"))))
(DFunDef false "map2VariantComment" (PWild PWild PWild) (EListLit))
(DTypeSig false "valueExportPrefix" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "valueExportPrefix" ((PVar "pub")) (EIf (EVar "pub") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "export")))) (EVar "Hardline")) (EVar "Nil")))
(DTypeSig false "defHeader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc"))))
(DFunDef false "defHeader" ((PVar "n") (PVar "pats")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))
(DTypeSig false "importForcedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "importForcedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "setImportForced" (TyFun (TyCon "Bool") (TyCon "Unit")))
(DFunDef false "setImportForced" ((PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "importForcedRef")) (EVar "b")))
(DTypeSig false "externBindDoc" (TyFun (TyCon "ExternBind") (TyCon "Doc")))
(DFunDef false "externBindDoc" ((PVar "b")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "bind ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "ebHost"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStringLit") (EFieldAccess (EVar "b") "ebSymbol")))) (ELit (LString "")))))))
(DTypeSig true "printDecl" (TyFun (TyCon "Decl") (TyCon "Doc")))
(DFunDef false "printDecl" ((PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "t"))))))
(DFunDef false "printDecl" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n")) (rf "edTy" (PVar "t")) (rf "edBinds" (PVar "bs"))) true))) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "sigTypeDoc") (EVar "t"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "externBindDoc")) (EVar "bs")))))))))
(DFunDef false "printDecl" ((PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "pats") (PVar "body") PWild PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DFunDef false "printDecl" ((PCon "DLetGroup" (PVar "pub") (PVar "bindings"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EVar "letGroupDecl") (EVar "bindings"))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataExtern" (PCon "True"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EApp (EVar "dataBodyDoc") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "derives")))))))
(DFunDef false "printDecl" ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "type ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printType") (EVar "rhs"))))))))
(DFunDef false "printDecl" ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "newtype ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "con"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "fty"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))))))
(DFunDef false "printDecl" ((PRec "DInterface" ((rf "pub" None) (rf "def" None) (rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EIf (EVar "def") (EApp (EVar "text") (ELit (LString "default "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "interface ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "typarams")) (EVar "typaramKinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "superDoc") (EVar "supers"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EVar "map") (EVar "ifaceMethodPiece")) (EVar "methods"))))))))))))
(DFunDef false "printDecl" ((PRec "DImpl" ((rf "pub" None) (rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "impl ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "implHead") (EVar "iface")) (EVar "tys"))) (EApp (EApp (EVar "Cat") (EApp (EVar "reqsDoc") (EVar "reqs"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EVar "map") (EVar "implMethodPiece")) (EVar "methods"))))))))))
(DFunDef false "printDecl" ((PCon "DUse" (PVar "pub") (PVar "path") PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "import ")))) (EApp (EApp (EVar "printUsePath") (EVar "path")) (EUnOp "!" (EVar "importForcedRef"))))))
(DFunDef false "printDecl" ((PCon "DEffect" (PVar "pub") (PVar "name") (PVar "domain") (PVar "axes") PWild PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "effDeclHead") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "effDomainDoc") (EVar "domain"))) (EApp (EVar "effAxesDoc") (EVar "axes"))))))
(DFunDef false "printDecl" ((PCon "DProp" (PVar "pub") (PVar "propName") (PVar "propParams") PWild (PVar "propBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "prop ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "propName")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "propParamDoc")) (EVar "propParams")))) (EApp (EVar "printDefRhs") (EVar "propBody")))))))
(DFunDef false "printDecl" ((PCon "DTest" (PVar "pub") (PVar "testName") PWild (PVar "testBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "test ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "testName")))) (EApp (EVar "printDefRhs") (EVar "testBody"))))))
(DFunDef false "printDecl" ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "attrDoc")) (EVar "attrs")))) (EApp (EVar "printDecl") (EVar "inner"))))
(DTypeSig false "methodsBlock" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "methodsBlock" ((PVar "ps")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "ps")))))
(DTypeSig false "propParamDoc" (TyFun (TyCon "PropParam") (TyCon "Doc")))
(DFunDef false "propParamDoc" ((PCon "PropParam" (PVar "x") PWild PWild (PVar "ty"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString ")")))))
(DTypeSig false "attrDoc" (TyFun (TyCon "Attr") (TyCon "Doc")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "None"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@deprecated")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "Some" (PVar "msg")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (ELit (LString "@deprecated ")) (EApp (EVar "escStringLit") (EVar "msg"))))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@inline")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrMustUse")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@must_use")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrNoInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@noinline")))) (EVar "Hardline")))
(DTypeSig false "letGroupDecl" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupDecl" ((PVar "bindings")) (EBlock (DoLet false false (PVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "True")) (EVar "bindings"))) (DoExpr (EApp (EVar "concatD") (EVar "docs")))))
(DTypeSig false "letGroupDeclGo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Doc")))))
(DFunDef false "letGroupDeclGo" (PWild (PList)) (EListLit))
(DFunDef false "letGroupDeclGo" ((PVar "first") (PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "first")) (EVar "name")) (EVar "clauses"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "docs") (PVar "nextFirst")) () (EBinOp "++" (EVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "nextFirst")) (EVar "rest"))))))))
(DTypeSig false "letGroupBindClauses" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Bool"))))))
(DFunDef false "letGroupBindClauses" ((PVar "first") PWild (PList)) (ETuple (EListLit) (EVar "first")))
(DFunDef false "letGroupBindClauses" ((PVar "first") (PVar "name") (PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "letGroupDeclClause") (EVar "first")) (EVar "name")) (EVar "c"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "False")) (EVar "name")) (EVar "cs"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "rest") (PVar "lastFirst")) () (ETuple (EBinOp "::" (EVar "d") (EVar "rest")) (EVar "lastFirst")))))))
(DTypeSig false "letGroupDeclClause" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Doc")))))
(DFunDef false "letGroupDeclClause" ((PVar "first") (PVar "name") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EIf (EVar "first") (EApp (EVar "text") (ELit (LString "let rec "))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "with ")))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DTypeSig false "superDoc" (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyCon "Doc")))
(DFunDef false "superDoc" ((PList)) (EVar "Nil"))
(DFunDef false "superDoc" ((PVar "supers")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "oneSuper")) (EVar "supers")))))
(DTypeSig false "oneSuper" (TyFun (TyCon "Super") (TyCon "Doc")))
(DFunDef false "oneSuper" ((PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "p"))))) (EVar "ps")))))
(DTypeSig false "ifaceMethodPiece" (TyFun (TyCon "IfaceMethod") (TyCon "Piece")))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "l"))) (EMatch (EVar "l") (arm (PCon "Some" (PVar "loc")) () (EMatch (EApp (EVar "locSpan") (EVar "loc")) (arm (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) () (EMatch (EApp (EApp (EApp (EVar "unitEndAfter") (ELit (LInt 6))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l")))))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l"))))))))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "l"))) (EBlock (DoLet false false (PVar "nameSpan") (EApp (EApp (EVar "optionOr") (EVar "noSpan")) (EApp (EApp (EVar "map") (EVar "locSpan")) (EVar "l")))) (DoExpr (EMatch (EApp (EApp (EVar "mergeSpan") (EVar "nameSpan")) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EVar "clauses")))) (EVar "l"))))))))))
(DTypeSig false "ifaceMethodDoc" (TyFun (TyCon "IfaceMethod") (TyCon "Doc")))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "ty")))))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "sepBy") (EVar "Hardline")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))))) (EVar "clauses"))))
(DTypeSig false "implHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Doc"))))
(DFunDef false "implHead" ((PVar "iface") (PVar "tys")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys")))))
(DTypeSig false "reqsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Doc")))
(DFunDef false "reqsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "reqsDoc" ((PVar "reqs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "oneReq")) (EVar "reqs")))))
(DTypeSig false "oneReq" (TyFun (TyCon "Require") (TyCon "Doc")))
(DFunDef false "oneReq" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "args")))))
(DTypeSig false "implMethodPiece" (TyFun (TyCon "ImplMethod") (TyCon "Piece")))
(DFunDef false "implMethodPiece" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 2))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "implMethodDoc") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "pats")) (EVar "body"))))))))))
(DTypeSig false "implMethodDoc" (TyFun (TyCon "ImplMethod") (TyCon "Doc")))
(DFunDef false "implMethodDoc" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))
(DTypeSig true "ppTy" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTy" ((PVar "t")) (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))
(DTypeSig false "ppTyPrec" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ppTyPrec" (PWild (PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EApp (EVar "tyConSurface") (EVar "s")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyVar" (PVar "s"))) (EVar "s"))
(DFunDef false "ppTyPrec" (PWild (PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyPrec") (ELit (LInt 0)))) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "x")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "b")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail"))) (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "csStr") (EMatch (EVar "cs") (arm (PList (PVar "c")) () (EApp (EVar "ppConstr") (EVar "c"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppConstr")) (EVar "cs")))) (ELit (LString ")")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "csStr"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))))))
(DTypeSig false "ppEffInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInside" ((PVar "effs") (PList)) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppEffAtom")) (EVar "effs"))))
(DFunDef false "ppEffInside" ((PList) (PVar "tails")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))
(DFunDef false "ppEffInside" ((PVar "effs") (PVar "tails")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppEffAtom")) (EVar "effs"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ""))))
(DTypeSig false "ppEffAtom" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtom" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a")))
(DTypeSig false "effDomainDoc" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "effDomainDoc" ((PCon "None")) (EVar "Nil"))
(DFunDef false "effDomainDoc" ((PCon "Some" (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "d"))))
(DTypeSig false "effDeclHead" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "effDeclHead" ((PCon "True")) (EApp (EVar "text") (ELit (LString "export effect "))))
(DFunDef false "effDeclHead" ((PCon "False")) (EApp (EVar "text") (ELit (LString "effect "))))
(DTypeSig false "ppConstr" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstr" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EIf (EApp (EVar "isEmptyL") (EVar "args")) (EVar "iface") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyPrec") (ELit (LInt 2)))) (EVar "args"))))) (ELit (LString "")))))
(DTypeSig true "exprToString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToString" ((PVar "e")) (EApp (EVar "render") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))))
(DTypeSig true "exprToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "exprToString") (EVar "e"))))
(DTypeSig true "defRhsToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "defRhsToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "render") (EApp (EVar "printDefRhs") (EVar "e")))))
(DTypeSig false "spellGenerated" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "spellGenerated" ((PVar "text")) (EBlock (DoLet false false (PTuple (PVar "pieces") (PVar "rest")) (EApp (EVar "generatedPieces") (EVar "text"))) (DoLet false false (PVar "names") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "pieces")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EVar "text") (EBlock (DoLet false false (PVar "spelled") (EApp (EApp (EApp (EVar "spellings") (EApp (EApp (EVar "freshNamePrefix") (ELit (LInt 0))) (EVar "text"))) (ELit (LInt 0))) (EVar "names"))) (DoExpr (EBinOp "++" (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EVar "spellPiece") (EVar "spelled"))) (EVar "pieces"))) (EVar "rest"))))))))
(DTypeSig false "freshNamePrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshNamePrefix" ((PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (ELit (LString "__pt")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (EVar "n")) (ELit (LString "x"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (EVar "prefix")) (EVar "text")) (EApp (EApp (EVar "freshNamePrefix") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "text")) (EVar "prefix")))))
(DTypeSig false "spellings" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "spellings" (PWild PWild (PList)) (EListLit))
(DFunDef false "spellings" ((PVar "prefix") (PVar "i") (PCons (PVar "g") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "g") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "spellings") (EVar "prefix")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "spellPiece" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "spellPiece" ((PVar "spelled") (PTuple (PVar "before") (PVar "g"))) (EBinOp "++" (EVar "before") (EApp (EApp (EVar "optionOr") (EVar "g")) (EApp (EApp (EVar "lookupAssoc") (EVar "g")) (EVar "spelled")))))
(DTypeSig false "generatedPieces" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "generatedPieces" ((PVar "text")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "text")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "at" (clause ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (lgb "finish" (clause ((PVar "from") (PVar "pieces")) (ETuple (EApp (EVar "reverseL") (EVar "pieces")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "n")) (EVar "text"))))) (lgb "scanCode" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "codeAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "named"))))) (lgb "codeAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "$"))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "identEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "j")) (EVar "j")) (EVar "stack")) (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "i")) (EVar "text")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EVar "j")) (EVar "text"))) (EVar "pieces"))) (EVar "True")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "not") (EVar "named"))) (EMatch (EApp (EApp (EVar "readCharacter") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "not") (EVar "named"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "'")))) (EMatch (EApp (EApp (EVar "readByteLiteral") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "True")))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EApp (EVar "openBrace") (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "}"))) (EMatch (EVar "stack") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCons (PLit (LInt 1)) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "outer")) (EVar "pieces"))) (arm (PCons (PVar "d") (PVar "outer")) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "::" (EBinOp "-" (EVar "d") (ELit (LInt 1))) (EVar "outer"))) (EVar "pieces")) (EVar "False")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "isIdentChar") (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (lgb "scanStr" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EVar "strAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces"))))) (lgb "strAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "{")))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EBinOp "::" (ELit (LInt 1)) (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "identEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "||" (EApp (EVar "isIdentChar") (EApp (EVar "at") (EVar "j"))) (EBinOp "==" (EApp (EVar "at") (EVar "j")) (ELit (LChar "$"))))) (EApp (EVar "identEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j"))))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "False"))))
(DTypeSig false "openBrace" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openBrace" ((PList)) (EListLit))
(DFunDef false "openBrace" ((PCons (PVar "d") (PVar "outer"))) (EBinOp "::" (EBinOp "+" (EVar "d") (ELit (LInt 1))) (EVar "outer")))
(DTypeSig true "declToString" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declToString" ((PVar "d")) (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))))
(DTypeSig true "programToString" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "programToString" ((PVar "decls")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "declLine")) (EVar "decls"))))
(DTypeSig false "declLine" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declLine" ((PVar "d")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))) (ELit (LString "\n"))))
(DTypeSig false "effAxesDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Doc")))
(DFunDef false "effAxesDoc" ((PList)) (EVar "Nil"))
(DFunDef false "effAxesDoc" ((PVar "axes")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "a")))) (ELit (LString ""))))) (EVar "axes"))))) (EApp (EVar "text") (ELit (LString ")"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "stripLocE" false) (mem "isPathThrough" false) (mem "firstTyLoc" false) (mem "EffAtomTy" true) (mem "qualifierSource" false) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "ctorBindersSurface" false) (mem "DeriveRef" true) (mem "deriveRefName" false) (mem "dDataUnresolved" false) (mem "KindAnn" true) (mem "tyParamSources" false) (mem "Loc" true) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "useMemberLoc" false) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" true) (mem "Attr" true) (mem "authTermsSurface" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("support" "util") ((mem "u64HalvesHex" false) (mem "i64HalvesLiteral" false) (mem "zipL" false) (mem "joinWith" false) (mem "listLen" false) (mem "allList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "escOneHex2" false) (mem "dedup" false) (mem "initList" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("array") ((mem "partitionPoint" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "sortBy" false) (mem "zipWith" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "hiddenInSource" false) (mem "isUpper" false) (mem "isIdentChar" false))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "readCharacter" false) (mem "readByteLiteral" false))))
(DUse false (UseAlias ("string") "S"))
(DData Public "Doc" () ((variant "Nil" (ConPos)) (variant "Text" (ConPos (TyCon "String"))) (variant "Cat" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Line" (ConPos)) (variant "Softline" (ConPos)) (variant "Hardline" (ConPos)) (variant "BlankLine" (ConPos)) (variant "Nest" (ConPos (TyCon "Int") (TyCon "Doc"))) (variant "Group" (ConPos (TyCon "Doc"))) (variant "FlatAlt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Alt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "AltBelow" (ConPos (TyCon "Int") (TyCon "Doc") (TyCon "Doc"))) (variant "Whole" (ConPos (TyCon "Doc"))) (variant "Hang" (ConPos (TyCon "String") (TyCon "Doc"))) (variant "LineComment" (ConPos (TyCon "String"))) (variant "Fill" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Doc"))))) ())
(DTypeSig false "text" (TyFun (TyCon "String") (TyCon "Doc")))
(DFunDef false "text" ((PVar "s")) (EApp (EVar "Text") (EVar "s")))
(DTypeSig false "group" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "group" ((PVar "d")) (EApp (EVar "Group") (EVar "d")))
(DTypeSig false "trailingCommaDoc" (TyCon "Doc"))
(DFunDef false "trailingCommaDoc" () (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Nil")))
(DTypeSig false "nest" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "nest" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EVar "d")))
(DTypeSig false "sepBy" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "sepBy" (PWild (PList)) (EVar "Nil"))
(DFunDef false "sepBy" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "sepBy" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "Cat") (EVar "x")) (EApp (EApp (EVar "Cat") (EVar "sep")) (EApp (EApp (EVar "sepBy") (EVar "sep")) (EVar "xs")))))
(DTypeSig false "concatD" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "concatD" ((PList)) (EVar "Nil"))
(DFunDef false "concatD" ((PCons (PVar "d") (PVar "ds"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EVar "ds"))))
(DTypeSig false "indentBlock" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "indentBlock" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "d"))))
(DData Public "Mode" () ((variant "Flat" (ConPos)) (variant "Broken" (ConPos))) ())
(DData Public "Item" () ((variant "Item" (ConPos (TyCon "Int") (TyCon "Mode") (TyCon "Doc")))) ())
(DTypeSig false "defaultWidth" (TyCon "Int"))
(DFunDef false "defaultWidth" () (ELit (LInt 80)))
(DTypeSig false "fillFlatDoc" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "fillFlatDoc" (PWild (PList)) (EVar "Nil"))
(DFunDef false "fillFlatDoc" ((PCon "False") (PVar "ds")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds")))
(DFunDef false "fillFlatDoc" ((PCon "True") (PVar "ds")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds"))))
(DTypeSig false "hangInline" (TyFun (TyCon "String") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "hangInline" ((PVar "sep") (PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "d"))))
(DTypeSig false "flatDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "flatDoc" ((PCon "Cat" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "flatDoc") (EVar "a"))) (EApp (EVar "flatDoc") (EVar "b"))))
(DFunDef false "flatDoc" ((PCon "Nest" (PVar "j") (PVar "d"))) (EApp (EApp (EVar "Nest") (EVar "j")) (EApp (EVar "flatDoc") (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Group" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Line")) (EApp (EVar "Text") (ELit (LString " "))))
(DFunDef false "flatDoc" ((PCon "Softline")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "flatDoc") (EVar "b")))
(DFunDef false "flatDoc" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "Whole" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Fill" (PVar "sf") (PVar "ds"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))))
(DFunDef false "flatDoc" ((PCon "Nil")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "Text" (PVar "s"))) (EApp (EVar "Text") (EVar "s")))
(DFunDef false "flatDoc" ((PCon "Hardline")) (EVar "Hardline"))
(DFunDef false "flatDoc" ((PCon "BlankLine")) (EVar "BlankLine"))
(DFunDef false "flatDoc" ((PCon "LineComment" (PVar "c"))) (EApp (EVar "LineComment") (EVar "c")))
(DTypeSig false "fits" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool"))))
(DFunDef false "fits" ((PVar "w") PWild) (EIf (EBinOp "<" (EVar "w") (ELit (LInt 0))) (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fits" (PWild (PList)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (ELit (LInt 1)))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Hardline")) PWild)) (EVar "False"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "BlankLine")) PWild)) (EVar "False"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" (PVar "n") (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "n")) (EVar "defaultWidth")) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "LineComment" PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "LineComment" PWild)) PWild)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "restEndsLine" (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool")))
(DFunDef false "restEndsLine" ((PList)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "restEndsLine") (EVar "z")) (EVar "False")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "LineComment" PWild)) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "spaceRunLen" (TyCon "Int"))
(DFunDef false "spaceRunLen" () (ELit (LInt 64)))
(DTypeSig false "spaceRun" (TyCon "String"))
(DFunDef false "spaceRun" () (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "spaceRunLen")) (ELit (LChar " ")))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EBinOp "<=" (EVar "n") (EVar "spaceRunLen")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "n")) (EVar "spaceRun")) (EIf (EVar "otherwise") (EBinOp "++" (EVar "spaceRun") (EApp (EVar "spaces") (EBinOp "-" (EVar "n") (EVar "spaceRunLen")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "newlineStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "newlineStr" ((PVar "i")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "spaces") (EVar "i"))))
(DTypeSig false "itemBroken" (TyFun (TyCon "Item") (TyCon "Item")))
(DFunDef false "itemBroken" ((PCon "Item" (PVar "i") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")))
(DTypeSig false "go" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "go" (PWild (PList)) (EListLit))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EVar "z")))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EVar "z")))
(DFunDef false "go" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Line")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "z"))))
(DFunDef false "go" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Softline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "z"))))
(DFunDef false "go" (PWild (PCons (PCon "Item" (PVar "i") PWild (PCon "Hardline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "z"))))
(DFunDef false "go" (PWild (PCons (PCon "Item" PWild PWild (PCon "BlankLine")) (PVar "z"))) (EBinOp "::" (ELit (LString "\n")) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Group" (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "flat") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EDictApp "flat")) (EApp (EApp (EVar "go") (EVar "col")) (EDictApp "flat")) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")) (EVar "z")))))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "b")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "FlatAlt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "a")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Alt" (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "b")) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "Alt") (EVar "a")) (EVar "b"))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "inline") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "i")) (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "Flat")) (EVar "d")) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "d"))))) (EVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "inline")) (EVar "z"))))))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "LineComment" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "s")))) (EApp (EApp (EMethodRef "map") (EVar "itemBroken")) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Fill" PWild (PList))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EVar "z")))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "False") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EApp (EApp (EVar "go") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))))
(DFunDef false "go" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "True") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EBlock (DoLet false false (PVar "rest") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "col")) (ELit (LInt 1)))) (EListLit (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "rest"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "rest")))))))
(DTypeSig true "render" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "render" ((PVar "doc")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit (EApp (EApp (EApp (EVar "Item") (ELit (LInt 0))) (EVar "Broken")) (EVar "doc"))))))
(DTypeSig false "goFlat" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "goFlat" ((PList)) (EListLit))
(DFunDef false "goFlat" ((PCons (PCon "Nil") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Text" (PVar "s")) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Line") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Softline") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Hardline") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "BlankLine") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Cat" (PVar "a") (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "z")))))
(DFunDef false "goFlat" ((PCons (PCon "Nest" PWild (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Group" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "FlatAlt" PWild (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "b") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Alt" (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "AltBelow" PWild (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Whole" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Hang" (PVar "sep") (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")) (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "LineComment" (PVar "s")) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Fill" (PVar "sf") (PVar "ds")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds")) (EVar "z"))))
(DTypeSig false "renderFlat" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "renderFlat" ((PVar "d")) (EApp (EVar "stringConcat") (EApp (EVar "goFlat") (EListLit (EVar "d")))))
(DData Public "PComment" () ((variant "PComment" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "String") (TyCon "Bool")))) ())
(DTypeSig false "pcLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcLine" ((PCon "PComment" (PVar "l") PWild PWild PWild)) (EVar "l"))
(DTypeSig false "pcText" (TyFun (TyCon "PComment") (TyCon "String")))
(DFunDef false "pcText" ((PCon "PComment" PWild PWild (PVar "t") PWild)) (EVar "t"))
(DTypeSig false "pcCol" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcCol" ((PCon "PComment" PWild (PVar "c") PWild PWild)) (EVar "c"))
(DTypeSig false "pcStandalone" (TyFun (TyCon "PComment") (TyCon "Bool")))
(DFunDef false "pcStandalone" ((PCon "PComment" PWild PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig false "pcEndLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcEndLine" ((PCon "PComment" (PVar "l") PWild (PVar "t") PWild)) (EBinOp "+" (EVar "l") (EApp (EApp (EVar "countNewlines") (EApp (EVar "stringToChars") (EVar "t"))) (ELit (LInt 0)))))
(DTypeSig false "countNewlines" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "countNewlines" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "commentsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "commentsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "commentBoundRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentBoundRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "commentsUsedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentsUsedRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "setComments" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "setComments" ((PVar "cs") (PVar "bound")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (ELit (LInt 0))))))
(DTypeSig false "declBoundRef" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "declBoundRef" () (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EVar "False"))))
(DTypeSig true "takeLeftoverComments" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "takeLeftoverComments" (PWild) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EListLit))) (DoExpr (EVar "cs"))))
(DTypeSig true "commentsPlaced" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "commentsPlaced" (PWild) (EUnOp "!" (EVar "commentsUsedRef")))
(DTypeSig false "popBefore" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "popBefore" ((PVar "line")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "spanBefore" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment"))))))
(DFunDef false "spanBefore" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanBefore" ((PVar "line") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "<" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "popTrailingAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popTrailingAt" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partTrailing") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partTrailing" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partTrailing" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp ">" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EApp (EVar "not") (EApp (EVar "pcStandalone") (EVar "c")))) (EBinOp ">=" (EApp (EVar "pcCol") (EVar "c")) (EVar "col"))) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EVar "c") (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "popDanglingBefore" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popDanglingBefore" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partDangling") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partDangling" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partDangling" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PCon "PComment" (PVar "cl") (PVar "cc") (PVar "t") (PVar "st")) (PVar "rest"))) (EIf (EBinOp ">=" (EVar "cl") (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "rest"))) (EIf (EBinOp ">=" (EVar "cc") (EVar "col")) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "withBound" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withBound" ((PVar "b") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "narrowed") (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (EVar "saved")))) (DoExpr (EIf (EVar "narrowed") (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "b")) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig false "withinBrackets" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withinBrackets" ((PVar "close") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EIf (EBinOp ">" (EVar "close") (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "close") (EVar "True"))) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EApp (EVar "withBound") (EVar "close")) (EVar "mk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig false "noClaimRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "noClaimRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "noClaimDoc" (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "noClaimDoc" ((PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "noClaimRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "True"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig false "pendingWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "pendingWithin" ((PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "anyWithin") (EVar "lo")) (EVar "hi")) (EUnOp "!" (EVar "commentsRef"))))
(DTypeSig false "anyWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyCon "Bool")))))
(DFunDef false "anyWithin" ((PVar "lo") (PVar "hi") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "c") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EApp (EVar "pcLine") (EVar "c")) (EVar "lo")) (EBinOp "<=" (EApp (EVar "pcLine") (EVar "c")) (EVar "hi"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DData Private "Span" () ((variant "Span" (ConNamed (field "startLine" (TyCon "Int")) (field "startCol" (TyCon "Int")) (field "endLine" (TyCon "Int")) (field "endCol" (TyCon "Int"))))) ())
(DTypeSig false "noSpan" (TyCon "Span"))
(DFunDef false "noSpan" () (EApp (EApp (EApp (EApp (EVar "Span") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "mergeSpan" (TyFun (TyCon "Span") (TyFun (TyCon "Span") (TyCon "Span"))))
(DFunDef false "mergeSpan" ((PAs "a" (PCon "Span" (PVar "a1") (PVar "c1") (PVar "b1") (PVar "d1"))) (PAs "b" (PCon "Span" (PVar "a2") (PVar "c2") (PVar "b2") (PVar "d2")))) (EIf (EBinOp "==" (EVar "a1") (ELit (LInt 0))) (EVar "b") (EIf (EBinOp "==" (EVar "a2") (ELit (LInt 0))) (EVar "a") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "earliest") (ETuple (EVar "a1") (EVar "c1"))) (ETuple (EVar "a2") (EVar "c2"))) (arm (PTuple (PVar "sl") (PVar "sc")) () (EMatch (EApp (EApp (EVar "latest") (ETuple (EVar "b1") (EVar "d1"))) (ETuple (EVar "b2") (EVar "d2"))) (arm (PTuple (PVar "el") (PVar "ec")) () (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earliest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "earliest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "<=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig false "latest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "latest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp ">" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp ">=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig false "spansOf" (TyFun (TyFun (TyVar "a") (TyCon "Span")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Span"))))
(DFunDef false "spansOf" (PWild (PList)) (EVar "noSpan"))
(DFunDef false "spansOf" ((PVar "f") (PList (PVar "x"))) (EApp (EVar "f") (EVar "x")))
(DFunDef false "spansOf" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "spansOf") (EVar "f")) (EVar "xs"))))
(DTypeSig false "locSpan" (TyFun (TyCon "Loc") (TyCon "Span")))
(DFunDef false "locSpan" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DTypeSig false "exprSpan" (TyFun (TyCon "Expr") (TyCon "Span")))
(DFunDef false "exprSpan" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "exprSpan" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "ELet" PWild PWild (PVar "p") (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "rhs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DFunDef false "exprSpan" ((PCon "EMatch" (PVar "sc") (PVar "arms"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "sc"))) (EApp (EApp (EVar "spansOf") (EVar "armSpan")) (EVar "arms"))))
(DFunDef false "exprSpan" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "letBindSpan")) (EVar "binds"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "spansOf") (EVar "guardArmSpan")) (EVar "arms")))
(DFunDef false "exprSpan" ((PVar "e")) (EApp (EApp (EVar "spansOf") (EVar "exprSpan")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "kvSpan" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Span")))
(DFunDef false "kvSpan" ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "k"))) (EApp (EVar "exprSpan") (EVar "v"))))
(DTypeSig false "letBindSpan" (TyFun (TyCon "LetBind") (TyCon "Span")))
(DFunDef false "letBindSpan" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses")))
(DTypeSig false "clauseSpan" (TyFun (TyCon "FunClause") (TyCon "Span")))
(DFunDef false "clauseSpan" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig false "patSpan" (TyFun (TyCon "Pat") (TyCon "Span")))
(DFunDef false "patSpan" ((PCon "PVar" PWild (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "patSpan" ((PCon "PAs" PWild (PVar "l") PWild (PVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p"))))
(DFunDef false "patSpan" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "a"))) (EApp (EVar "patSpan") (EVar "b"))))
(DFunDef false "patSpan" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PRec" PWild PWild (PVar "fs") PWild)) (EApp (EApp (EVar "spansOf") (EVar "recPatFieldSpan")) (EVar "fs")))
(DFunDef false "patSpan" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "patSpan") (EVar "p")))
(DFunDef false "patSpan" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EMatch (EApp (EVar "firstTyLoc") (EVar "t")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "locSpan") (EVar "l")))) (arm (PCon "None") () (EApp (EVar "patSpan") (EVar "p")))))
(DFunDef false "patSpan" (PWild) (EVar "noSpan"))
(DTypeSig false "recPatFieldSpan" (TyFun (TyCon "RecPatField") (TyCon "Span")))
(DFunDef false "recPatFieldSpan" ((PCon "RecPatField" PWild (PVar "l") PWild (PVar "q"))) (EMatch (EVar "q") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p")))) (arm (PCon "None") () (EApp (EVar "locSpan") (EVar "l")))))
(DTypeSig false "guardSpan" (TyFun (TyCon "Guard") (TyCon "Span")))
(DFunDef false "guardSpan" ((PCon "GBool" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "guardSpan" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DTypeSig false "armSpan" (TyFun (TyCon "Arm") (TyCon "Span")))
(DFunDef false "armSpan" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DTypeSig false "guardArmSpan" (TyFun (TyCon "GuardArm") (TyCon "Span")))
(DFunDef false "guardArmSpan" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig false "stmtSpan" (TyFun (TyCon "DoStmt") (TyCon "Span")))
(DFunDef false "stmtSpan" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "stmtSpan" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DData Private "Piece" () ((variant "Piece" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyFun (TyCon "Unit") (TyCon "Doc"))))) ())
(DData Private "PieceOut" () ((variant "PieceOut" (ConPos (TyCon "Bool") (TyCon "Doc")))) ())
(DTypeSig false "pieceOutDoc" (TyFun (TyCon "PieceOut") (TyCon "Doc")))
(DFunDef false "pieceOutDoc" ((PCon "PieceOut" PWild (PVar "d"))) (EVar "d"))
(DTypeSig false "exprPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "exprPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))))))
(DTypeSig false "pieceDocs" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))
(DFunDef false "pieceDocs" ((PVar "sepAfter") (PVar "ps")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "bracketed")) (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoLet false false (PVar "deeper") (EIf (EVar "bracketed") (ELit (LInt 0)) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "sepAfter")) (EBinOp "+" (EApp (EVar "firstPieceCol") (EVar "ps")) (EVar "deeper"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig false "pieceDocsHard" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut"))))
(DFunDef false "pieceDocsHard" ((PVar "ps")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "noSep")) (EApp (EVar "firstPieceCol") (EVar "ps"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig false "firstPieceCol" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Int")))
(DFunDef false "firstPieceCol" ((PCons (PCon "Piece" PWild (PVar "sc") PWild PWild PWild) PWild)) (EVar "sc"))
(DFunDef false "firstPieceCol" ((PList)) (ELit (LInt 0)))
(DTypeSig false "pieceDocsGo" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))))
(DFunDef false "pieceDocsGo" ((PVar "sepAfter") (PVar "dangCol") (PVar "prevEnd0") (PVar "pieces")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "prevEnd") (PCons (PCon "Piece" (PVar "s") (PVar "_sc") (PVar "en") (PVar "ec") (PVar "mk")) (PVar "rest"))) (EBlock (DoLet false false (PVar "isLast") (EApp (EVar "isEmptyL") (EVar "rest"))) (DoLet false false (PVar "bound") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "nextStart") (EMatch (EVar "rest") (arm (PCons (PCon "Piece" (PVar "s2") PWild PWild PWild PWild) PWild) () (EIf (EBinOp ">" (EVar "s2") (ELit (LInt 0))) (EVar "s2") (EVar "bound"))) (arm (PList) () (EVar "bound")))) (DoLet false false (PVar "claim") (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef")))) (DoLet false false (PVar "leading") (EIf (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoLet false false (PVar "firstLine") (EMatch (EVar "leading") (arm (PCons (PVar "c") PWild) () (EApp (EVar "pcLine") (EVar "c"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "blankBefore") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "prevEnd") (ELit (LInt 0))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "-" (EVar "firstLine") (EVar "prevEnd")) (ELit (LInt 2))))) (DoLet false false (PVar "leadDoc") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (DoLet false false (PVar "trailing") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "en") (ELit (LInt 0)))) (EBinOp ">" (EVar "nextStart") (EVar "en"))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "nextStart"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EVar "trailing")))) (DoLet false false (PVar "dangling") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EVar "isLast")) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp "==" (EVar "nextStart") (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))))) (EApp (EApp (EVar "popDanglingBefore") (EVar "nextStart")) (EVar "dangCol")) (EListLit))) (DoLet false false (PVar "dangDoc") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "dangling")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "Cat") (EVar "leadDoc")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "sepAfter") (EVar "isLast"))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EVar "dangDoc")))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "PieceOut") (EVar "blankBefore")) (EVar "out")) (EApp (EApp (EVar "go") (EIf (EBinOp ">" (EVar "en") (ELit (LInt 0))) (EVar "en") (EVar "prevEnd"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "prevEnd0")) (EVar "pieces"))))
(DTypeSig false "leadingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Doc"))))
(DFunDef false "leadingCommentsDoc" ((PList) PWild) (EVar "Nil"))
(DFunDef false "leadingCommentsDoc" ((PCons (PVar "c") (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "nextLine") (EMatch (EVar "rest") (arm (PCons (PVar "c2") PWild) () (EApp (EVar "pcLine") (EVar "c2"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "gap") (EIf (EBinOp ">=" (EBinOp "-" (EVar "nextLine") (EApp (EVar "pcEndLine") (EVar "c"))) (ELit (LInt 2))) (EVar "BlankLine") (EVar "Nil"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))) (EApp (EApp (EVar "Cat") (EVar "gap")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "leadingCommentsDoc") (EVar "rest")) (EVar "s"))))))))
(DTypeSig false "noSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "noSep" (PWild) (EVar "Nil"))
(DTypeSig false "soloDoc" (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "soloDoc" ((PVar "e") (PVar "mk")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EVar "joinLine") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "mk"))))))))
(DTypeSig false "commaSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "commaSep" ((PVar "isLast")) (EIf (EVar "isLast") (EVar "trailingCommaDoc") (EApp (EVar "text") (ELit (LString ",")))))
(DTypeSig false "joinHard" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHard" ((PList)) (EVar "Nil"))
(DFunDef false "joinHard" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))
(DTypeSig false "joinHardRest" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHardRest" ((PList)) (EVar "Nil"))
(DFunDef false "joinHardRest" ((PCons (PCon "PieceOut" (PVar "blank") (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EIf (EVar "blank") (EVar "BlankLine") (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))))
(DTypeSig false "joinLine" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinLine" ((PList)) (EVar "Nil"))
(DFunDef false "joinLine" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "pieceOutDoc") (EVar "p"))))) (EVar "rest")))))
(DTypeSig false "anyCommented" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Bool")))
(DFunDef false "anyCommented" ((PList)) (EVar "False"))
(DFunDef false "anyCommented" ((PVar "ps")) (EBlock (DoLet false false (PVar "lo") (EFieldAccess (EApp (EApp (EVar "spansOf") (EVar "pieceSpan")) (EVar "ps")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "lo") (ELit (LInt 0))) (EApp (EApp (EVar "pendingWithin") (EVar "lo")) (EBinOp "-" (EUnOp "!" (EVar "commentBoundRef")) (ELit (LInt 1))))))))
(DTypeSig false "pieceSpan" (TyFun (TyCon "Piece") (TyCon "Span")))
(DFunDef false "pieceSpan" ((PCon "Piece" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec") PWild)) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")))
(DTypeSig false "bracketedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "bracketedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "bracketed" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "bracketed" ((PVar "inside") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "bracketedRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "inside"))) (DoLet false false (PVar "made") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "saved"))) (DoExpr (EVar "made"))))
(DTypeSig false "delimitedPieces" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc"))))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Softline"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))))
(DTypeSig false "filledDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PVar "items")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EApp (EVar "Fill") (EVar "False")) (EApp (EVar "commaJoinFill") (EVar "items")))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))
(DTypeSig false "commaJoinFill" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "Doc"))))
(DFunDef false "commaJoinFill" ((PList)) (EListLit))
(DFunDef false "commaJoinFill" ((PList (PVar "d"))) (EListLit (EVar "d")))
(DFunDef false "commaJoinFill" ((PCons (PVar "d") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ",")))) (EApp (EVar "commaJoinFill") (EVar "ds"))))
(DTypeSig false "bracedPieces" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedPieces" ((PVar "open_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (ELit (LString "}")))))
(DFunDef false "bracedPieces" ((PVar "open_") (PVar "forced") (PVar "ps")) (EApp (EApp (EApp (EVar "bracedAfter") (EApp (EVar "text") (EVar "open_"))) (EVar "forced")) (EVar "ps")))
(DTypeSig false "bracedAfter" (TyFun (TyCon "Doc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedAfter" ((PVar "openD") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "openD")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Line"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "}"))))))))))
(DTypeSig false "trailingCommasRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trailingCommasRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setTrailingCommas" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setTrailingCommas" ((PVar "cs")) (EApp (EApp (EVar "$setRef") (EVar "trailingCommasRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpPos")) (EVar "cs")))))
(DTypeSig false "cmpPos" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpPos" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "==" (EVar "l1") (EVar "l2")) (EApp (EApp (EMethodRef "compare") (EVar "c1")) (EVar "c2")) (EApp (EApp (EMethodRef "compare") (EVar "l1")) (EVar "l2"))))
(DTypeSig false "posLowerBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "posLowerBound" ((PVar "arr") (PVar "line") (PVar "col")) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<" (EVar "c") (EVar "col")))))) (EVar "arr")))
(DTypeSig false "inHoleRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "inHoleRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "literalForced" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))
(DFunDef false "literalForced" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "trailingCommasRef"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "posLowerBound") (EVar "arr")) (EVar "el")) (EVar "ec"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "inHoleRef"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (ETuple (EVar "el") (EVar "ec")))))))
(DFunDef false "literalForced" ((PCon "None")) (EVar "False"))
(DTypeSig false "escapeCharLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeCharLit" ((PVar "c")) (EMatch (EApp (EVar "shortCharEscape") (EVar "c")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1))) (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EVar "c")))))))
(DTypeSig false "shortCharEscape" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "shortCharEscape" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "'"))) (EApp (EVar "Some") (ELit (LString "\\'"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\\"))) (EApp (EVar "Some") (ELit (LString "\\\\"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\n"))) (EApp (EVar "Some") (ELit (LString "\\n"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\t"))) (EApp (EVar "Some") (ELit (LString "\\t"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\r"))) (EApp (EVar "Some") (ELit (LString "\\r"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\0"))) (EApp (EVar "Some") (ELit (LString "\\0"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "escapeByteLit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escapeByteLit" ((PVar "n")) (EMatch (EApp (EVar "charFromCode") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EBlock (DoLet false false (PVar "s") (EApp (EVar "charToStr") (EVar "c"))) (DoExpr (EMatch (EApp (EVar "shortCharEscape") (EVar "s")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 32))) (EBinOp "<" (EVar "n") (ELit (LInt 127)))) (EVar "s") (EApp (EVar "byteHexEscape") (EVar "n")))))))) (arm (PCon "None") () (EApp (EVar "byteHexEscape") (EVar "n")))))
(DTypeSig false "byteHexEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "byteHexEscape" ((PVar "n")) (EBinOp "++" (ELit (LString "\\x")) (EApp (EVar "Hex.encodeUpper") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (EVar "n"))))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "codeHex") (EVar "n")))) (ELit (LString "}"))))
(DTypeSig false "codeHex" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeHex" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 256))) (EApp (EVar "escOneHex2") (EVar "n")) (EBinOp "++" (EApp (EVar "codeHex") (EBinOp "/" (EVar "n") (ELit (LInt 256)))) (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))))
(DTypeSig false "escStringLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStringLit" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "hidden") (EIf (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (ELit (LInt 0))) (EVar "hiddenAlone") (EVar "hiddenInSource"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hidden")) (EVar "cs")))) (ELit (LString "\""))))))
(DTypeSig false "allHiddenAlone" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allHiddenAlone" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "escSChars" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escSChars" ((PVar "hidden") (PVar "cs")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "escSOne") (EVar "hidden")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "escSOne" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "escSOne" ((PVar "hidden") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\0"))) (ELit (LString "\\0")) (EIf (EApp (EVar "hidden") (EApp (EVar "charCode") (EVar "c"))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "printLit" (TyFun (TyCon "Lit") (TyCon "Doc")))
(DFunDef false "printLit" ((PCon "LInt" (PVar "n"))) (EApp (EVar "text") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "printLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "text") (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString ".")))) (EBinOp "++" (EVar "s") (ELit (LString "0"))) (EVar "s"))))))
(DFunDef false "printLit" ((PCon "LString" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "s"))))
(DFunDef false "printLit" ((PCon "LChar" (PVar "c"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "escapeCharLit") (EVar "c"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "b'")) (EApp (EVar "escapeByteLit") (EVar "n"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LBool" (PVar "b"))) (EApp (EVar "text") (EIf (EVar "b") (ELit (LString "True")) (ELit (LString "False")))))
(DFunDef false "printLit" ((PCon "LUnit")) (EApp (EVar "text") (ELit (LString "()"))))
(DFunDef false "printLit" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))))
(DFunDef false "printLit" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EApp (EApp (EVar "i64HalvesLiteral") (EVar "hi")) (EVar "lo"))))
(DTypeSig false "isNegLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isNegLit" ((PCon "LInt" (PVar "n"))) (EBinOp "<" (EVar "n") (ELit (LInt 0))))
(DFunDef false "isNegLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "-")))))))
(DFunDef false "isNegLit" ((PCon "LI64" (PVar "hi") PWild)) (EBinOp ">=" (EVar "hi") (ELit (LInt 2147483648))))
(DFunDef false "isNegLit" (PWild) (EVar "False"))
(DTypeSig false "tyConSurface" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple2__"))) (ELit (LString "(,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple3__"))) (ELit (LString "(,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple4__"))) (ELit (LString "(,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple5__"))) (ELit (LString "(,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple6__"))) (ELit (LString "(,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple7__"))) (ELit (LString "(,,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple8__"))) (ELit (LString "(,,,,,,,)")))
(DFunDef false "tyConSurface" ((PVar "n")) (EVar "n"))
(DTypeSig false "printType" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printType" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printType" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printType" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " -> ")))) (EApp (EVar "printType") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printType")) (EVar "ts")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EVar "inside")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "> ")))) (EApp (EVar "printRowResult") (EVar "t"))))))))
(DFunDef false "printType" ((PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyRow" (PVar "es") (PVar "tail") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (EApp (EVar "text") (ELit (LString ">"))))))
(DFunDef false "printType" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EVar "text") (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps"))))
(DFunDef false "printType" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printType" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")")))))))))
(DFunDef false "printType" ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString ""))))))
(DTypeSig false "constraintsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Doc")))
(DFunDef false "constraintsDoc" ((PList (PVar "c"))) (EApp (EVar "printConstraint") (EVar "c")))
(DFunDef false "constraintsDoc" ((PVar "cs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printConstraint")) (EVar "cs")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "sigTypeDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "sigTypeDoc" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =>")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "t"))))))))
(DFunDef false "sigTypeDoc" ((PVar "t")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "arrowChain") (EVar "t")))))
(DTypeSig false "arrowChain" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "arrowChain" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ->")))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "b"))))))
(DFunDef false "arrowChain" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "effectInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc"))))
(DFunDef false "effectInside" ((PVar "es") (PList)) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "effAtomDoc")) (EVar "es"))))
(DFunDef false "effectInside" ((PList) (PVar "tails")) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))
(DFunDef false "effectInside" ((PVar "es") (PVar "tails")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "effAtomDoc")) (EVar "es")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))))
(DTypeSig false "effAtomDoc" (TyFun (TyCon "EffAtomTy") (TyCon "Doc")))
(DFunDef false "effAtomDoc" ((PVar "a")) (EApp (EVar "text") (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a"))))
(DTypeSig false "printConstraint" (TyFun (TyCon "Constraint") (TyCon "Doc")))
(DFunDef false "printConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "a"))))) (EVar "args")))))
(DTypeSig false "printRowResult" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printRowResult" ((PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "ns")) (EVar "l"))))
(DFunDef false "printRowResult" ((PVar "t")) (EApp (EVar "printTypeAppLhs") (EVar "t")))
(DTypeSig false "printTypeAtom" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAtom" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printTypeAtom" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printTypeAtom" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "printType") (EApp (EVar "TyTuple") (EVar "ts"))))
(DFunDef false "printTypeAtom" ((PCon "TyRow" (PVar "es") (PVar "tail") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "tail")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyAuth" (PVar "p") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "d"))))
(DFunDef false "printTypeAtom" ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "printTypeFunLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeFunLhs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tail")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "printTypeAppLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAppLhs" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))))
(DFunDef false "printTypeAppLhs" ((PVar "t")) (EApp (EVar "printTypeAtom") (EVar "t")))
(DTypeSig false "printPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPat" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (ELit (LString "_")) (EVar "x"))))
(DFunDef false "printPat" ((PCon "PWild")) (EApp (EVar "text") (ELit (LString "_"))))
(DFunDef false "printPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPat") (EVar "p")))
(DFunDef false "printPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PList))) (EApp (EVar "text") (EVar "c")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PVar "pats"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EVar "text") (ELit (LString ")")))))))
(DFunDef false "printPat" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatAtom") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " :: ")))) (EApp (EVar "printPatNoBareOr") (EVar "b")))))
(DFunDef false "printPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatArm")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatListElem")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString "]"))))))
(DFunDef false "printPat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatArm")) (EVar "ps"))))
(DFunDef false "printPat" ((PCon "PAs" (PVar "x") PWild PWild (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EVar "printPatAtom") (EVar "inner")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PList) (PCon "False"))) (EApp (EVar "text") (EBinOp "++" (EVar "name") (ELit (LString " {}")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PVar "fields") (PVar "rest"))) (EBlock (DoLet false false (PVar "fieldDocs") (EApp (EApp (EMethodRef "map") (EVar "recPatFieldDoc")) (EVar "fields"))) (DoLet false false (PVar "all") (EIf (EVar "rest") (EBinOp "++" (EVar "fieldDocs") (EListLit (EApp (EVar "text") (ELit (LString "..."))))) (EVar "fieldDocs"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EDictApp "all"))) (EApp (EVar "text") (ELit (LString " }")))))))))
(DFunDef false "printPat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLit") (EVar "lo"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EVar "printLit") (EVar "hi")))))
(DFunDef false "printPat" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "recPatFieldDoc" (TyFun (TyCon "RecPatField") (TyCon "Doc")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "None"))) (EApp (EVar "text") (EVar "k")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "Some" (PVar "q")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printPatNoBareOr") (EVar "q")))))
(DTypeSig false "printPatAtom" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatAtom" ((PCon "PVar" (PVar "x") (PVar "l") (PVar "bid"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EVar "bid"))))
(DFunDef false "printPatAtom" ((PCon "PWild")) (EApp (EVar "printPat") (EVar "PWild")))
(DFunDef false "printPatAtom" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatAtom") (EVar "p")))
(DFunDef false "printPatAtom" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printPat") (EApp (EVar "PLit") (EVar "l"))))
(DFunDef false "printPatAtom" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PTuple") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PList" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PList") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EVar "fs")) (EVar "r")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatAtom" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl"))))
(DFunDef false "printPatAtom" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EVar "printPat") (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "t"))))
(DFunDef false "printPatAtom" ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "lamParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc")))
(DFunDef false "lamParamsDoc" ((PCons (PVar "p") (PAs "rest" (PCons PWild PWild)))) (EBlock (DoLet false false (PVar "first") (EIf (EApp (EVar "isBareCtorPat") (EVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPatAtom") (EVar "p")))) (DoExpr (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EBinOp "::" (EVar "first") (EApp (EApp (EMethodRef "map") (EVar "printPatAtom")) (EVar "rest")))))))
(DFunDef false "lamParamsDoc" ((PVar "pats")) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatAtom")) (EVar "pats"))))
(DTypeSig false "isBareCtorPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBareCtorPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "isBareCtorPat") (EVar "p")))
(DFunDef false "isBareCtorPat" ((PCon "PCon" PWild PWild (PList))) (EVar "True"))
(DFunDef false "isBareCtorPat" ((PCon "PLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "isBareCtorPat" (PWild) (EVar "False"))
(DTypeSig false "printPatNoBareOr" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatNoBareOr" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EVar "POr") (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatNoBareOr" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatNoBareOr") (EVar "p")))
(DFunDef false "printPatNoBareOr" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
(DTypeSig false "printPatListElem" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatListElem" ((PCon "POr" (PVar "ps"))) (EApp (EVar "printPatNoBareOr") (EApp (EVar "POr") (EVar "ps"))))
(DFunDef false "printPatListElem" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatListElem") (EVar "p")))
(DFunDef false "printPatListElem" ((PVar "p")) (EApp (EVar "printPatArm") (EVar "p")))
(DTypeSig false "printPatArm" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatArm" ((PCon "PCon" (PVar "c") PWild (PCons (PVar "p") (PVar "ps")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "q"))))) (EBinOp "::" (EVar "p") (EVar "ps"))))))
(DFunDef false "printPatArm" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatArm") (EVar "p")))
(DFunDef false "printPatArm" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
(DTypeSig false "precTop" (TyCon "Int"))
(DFunDef false "precTop" () (ELit (LInt 0)))
(DTypeSig false "precAssign" (TyCon "Int"))
(DFunDef false "precAssign" () (ELit (LInt 1)))
(DTypeSig false "precPipe" (TyCon "Int"))
(DFunDef false "precPipe" () (ELit (LInt 2)))
(DTypeSig false "precCompose" (TyCon "Int"))
(DFunDef false "precCompose" () (ELit (LInt 3)))
(DTypeSig false "precOr" (TyCon "Int"))
(DFunDef false "precOr" () (ELit (LInt 4)))
(DTypeSig false "precAnd" (TyCon "Int"))
(DFunDef false "precAnd" () (ELit (LInt 5)))
(DTypeSig false "precCmp" (TyCon "Int"))
(DFunDef false "precCmp" () (ELit (LInt 6)))
(DTypeSig false "precCons" (TyCon "Int"))
(DFunDef false "precCons" () (ELit (LInt 7)))
(DTypeSig false "precAppend" (TyCon "Int"))
(DFunDef false "precAppend" () (ELit (LInt 8)))
(DTypeSig false "precAdd" (TyCon "Int"))
(DFunDef false "precAdd" () (ELit (LInt 9)))
(DTypeSig false "precMul" (TyCon "Int"))
(DFunDef false "precMul" () (ELit (LInt 10)))
(DTypeSig false "precInfix" (TyCon "Int"))
(DFunDef false "precInfix" () (ELit (LInt 11)))
(DTypeSig false "precApp" (TyCon "Int"))
(DFunDef false "precApp" () (ELit (LInt 12)))
(DTypeSig false "precUnary" (TyCon "Int"))
(DFunDef false "precUnary" () (ELit (LInt 13)))
(DTypeSig false "precPostfix" (TyCon "Int"))
(DFunDef false "precPostfix" () (ELit (LInt 14)))
(DTypeSig false "precAtom" (TyCon "Int"))
(DFunDef false "precAtom" () (ELit (LInt 15)))
(DTypeSig false "binopPrec" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "binopPrec" ((PVar "op")) (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EVar "precAssign") (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EVar "precPipe") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<<"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "||"))) (EVar "precOr") (EIf (EBinOp "==" (EVar "op") (ELit (LString "&&"))) (EVar "precAnd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "precCons") (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EVar "precAppend") (EIf (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "*"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (EVar "precMul") (EIf (EVar "otherwise") (EVar "precInfix") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))))))))))))
(DTypeSig false "isRightAssoc" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRightAssoc" ((PLit (LString "::"))) (EVar "True"))
(DFunDef false "isRightAssoc" ((PLit (LString ":="))) (EVar "True"))
(DFunDef false "isRightAssoc" (PWild) (EVar "False"))
(DTypeSig false "exprPrec" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "exprPrec" ((PCon "ELit" (PVar "l"))) (EIf (EApp (EVar "isNegLit") (EVar "l")) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVar" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERef" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodRef" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictApp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ETuple" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EArrayLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EListLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMapLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESetLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EStringInterp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordCreate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordUpdate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVariantUpdate" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeList" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeArray" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESlice" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EFieldAccess" PWild PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EIndex" PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EUnOp" PWild PWild PWild)) (EVar "precUnary"))
(DFunDef false "exprPrec" ((PCon "EApp" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EInfix" PWild PWild PWild)) (EVar "precInfix"))
(DFunDef false "exprPrec" ((PCon "EBinOp" (PVar "op") PWild PWild PWild)) (EApp (EVar "binopPrec") (EVar "op")))
(DFunDef false "exprPrec" ((PCon "ESection" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EAsPat" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EOrPat" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELam" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELet" PWild PWild PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELetGroup" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EIf" PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EMatch" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EBlock" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EDo" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EHeadAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EGuards" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EVarAt" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
(DFunDef false "exprPrec" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
(DTypeSig false "isKeywordBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isKeywordBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "ifLetParts" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "ifLetParts" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" (PVar "sc") (PList (PCon "Arm" (PVar "p") (PList) (PVar "t")) (PCon "Arm" (PCon "PVar" (PVar "miss") PWild PWild) (PList) (PVar "els")))) ((GBool (EBinOp "==" (EVar "miss") (EVar "guardMissName")))) (EApp (EVar "Some") (ETuple (EVar "p") (EVar "sc") (EVar "t") (EVar "els")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isBareBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isGuardsBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isGuardsBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isUnitLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isUnitLit" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LUnit")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isDelimitedBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDelimitedBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isHuggableArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHuggableArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EMatch" PWild PWild) () (EVar "True")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "appHugsLast" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "appHugsLast" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EBinOp "&&" (EApp (EVar "isHuggableArg") (EVar "lastArg")) (EApp (EApp (EVar "allList") (EVar "isSimpleArg")) (EApp (EVar "initList") (EVar "args"))))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "isSimpleArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSimpleArg" ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isHuggableArg") (EVar "e"))))
(DTypeSig false "isFillAtom" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFillAtom" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "ERef" PWild PWild) () (EVar "True")) (arm (PCon "EMethodRef" PWild) () (EVar "True")) (arm (PCon "EDictApp" PWild) () (EVar "True")) (arm (PCon "EUnOp" (PVar "op") (PVar "inner") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EVar "isFillAtom") (EVar "inner")))) (arm (POr (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild)) () (EVar "False"))))
(DTypeSig false "isFillable" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "isFillable" ((PVar "es")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "es")) (ELit (LInt 2))) (EApp (EApp (EVar "allList") (EVar "isFillAtom")) (EVar "es"))))
(DTypeSig false "collectionDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Doc"))))))
(DFunDef false "collectionDoc" ((PVar "open_") (PVar "close_") (PVar "loc") (PVar "es")) (EBlock (DoLet false false (PVar "forced") (EApp (EVar "literalForced") (EVar "loc"))) (DoLet false false (PVar "ps") (EApp (EApp (EMethodRef "map") (EVar "exprPiece")) (EVar "es"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "forced")) (EApp (EVar "isFillable") (EVar "es"))) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EApp (EApp (EApp (EVar "filledDocs") (EVar "open_")) (EVar "close_")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))) (EVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (EVar "open_")) (EVar "close_")) (EVar "forced")) (EVar "ps"))))))
(DTypeSig false "startsWithMinus" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "startsWithMinus" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PVar "op") PWild PWild) () (EBinOp "==" (EVar "op") (ELit (LString "-")))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm PWild () (EVar "False"))))
(DTypeSig false "printExpr" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExpr" ((PVar "minPrec") (PVar "e")) (EIf (EBinOp "<" (EApp (EVar "exprPrec") (EVar "e")) (EVar "minPrec")) (EApp (EVar "parenDoc") (EVar "e")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))
(DTypeSig false "parenDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "parenDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "d") (EMatch (EApp (EVar "ifLetParts") (EVar "e")) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "group") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "bracketedWhenBroken" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "bracketedWhenBroken" ((PVar "d")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString "(")))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ")")))) (EVar "Nil"))))))
(DTypeSig false "doKeyword" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "doKeyword" ((PCon "True")) (ELit (LString "defer")))
(DFunDef false "doKeyword" ((PCon "False")) (ELit (LString "do")))
(DTypeSig false "printExprRaw" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printExprRaw" (PWild (PCon "ENumLit" (PVar "n") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EApp (EVar "intToString") (EVar "n")) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ERef" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodRef" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictApp" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "printAppSpine") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELet" PWild (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "e2")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "printELet") (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "e2")))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELetGroup" (PVar "bindings") (PVar "body")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EVar "letRecInDoc") (EVar "bindings")) (EVar "body")))))
(DFunDef false "printExprRaw" (PWild (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "printIf") (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EApp (EVar "printBinOp") (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf"))))
(DFunDef false "printExprRaw" (PWild (PCon "EUnOp" (PVar "op") (PVar "e") PWild)) (EIf (EBinOp "||" (EApp (EVar "startsWithMinus") (EVar "e")) (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "!"))) (EApp (EVar "isTightDerefArg") (EVar "e")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EApp (EVar "text") (EVar "f")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordCreate" (PVar "n") PWild (PVar "fs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "fieldAssignPiece")) (EVar "fs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "{ ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EVariantUpdate" (PVar "c") PWild (PVar "e") (PVar "fs"))) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "[|"))) (ELit (LString "|]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "["))) (ELit (LString "]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "mapKvPiece")) (EVar "kvs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "setElemPiece")) (EVar "es"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "("))) (ELit (LString ")"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "exprPiece")) (EVar "es"))))
(DFunDef false "printExprRaw" (PWild (PCon "EIndex" (PVar "e") (PVar "i"))) (EApp (EApp (EVar "Cat") (EApp (EVar "indexedDoc") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "i"))) (EApp (EVar "text") (ELit (LString "]")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EMatch" (PVar "sc") (PVar "arms"))) (EMatch (EApp (EVar "ifLetParts") (EApp (EApp (EVar "EMatch") (EVar "sc")) (EVar "arms"))) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "bracketedWhenBroken") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printMatch") (EVar "sc")) (EVar "arms")))))
(DFunDef false "printExprRaw" (PWild (PCon "EGuards" (PVar "arms"))) (EApp (EVar "printGuardArms") (EVar "arms")))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecBare" (PVar "op") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild))) (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (EBinOp "+" (EApp (EVar "binopPrec") (EVar "op")) (ELit (LInt 1))) (EApp (EVar "binopPrec") (EVar "op")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString " _)"))))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EAsPat" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EApp (EVar "printExpr") (EVar "precAtom")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "printExpr") (EVar "precTop"))) (EVar "es")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "printBlock") (EVar "stmts")))
(DFunDef false "printExprRaw" (PWild (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "doKeyword") (EVar "d")))) (EApp (EVar "printBlock") (EVar "stmts"))))
(DFunDef false "printExprRaw" (PWild (PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precAssign")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printExprRaw" (PWild (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " `")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "` ")))) (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "r")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\"")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "interpPartDoc")) (EVar "parts")))) (EApp (EVar "text") (ELit (LString "\""))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[|")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "|]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESlice" (PVar "e") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]")))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EVarAt" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EApp (EVar "Some") (EVar "l"))) (EVar "e")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EVar "loc")) (EVar "e")))
(DTypeSig false "indexedDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "indexedDoc" ((PVar "e")) (EIf (EApp (EVar "endsWithBrace") (EVar "e")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))))
(DTypeSig false "endsWithBrace" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsWithBrace" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordCreate" PWild PWild PWild) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild PWild) () (EVar "True")) (arm (PCon "ESetLit" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "updateBaseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "updateBaseDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "prec") (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" PWild PWild) () (EVar "precTop")) (arm PWild () (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "closedBefore") (EVar "e")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EVar "d") (EApp (EVar "text") (EApp (EVar "renderFlat") (EVar "d")))))))
(DTypeSig false "updatePieces" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Doc"))))))
(DFunDef false "updatePieces" ((PVar "headD") (PVar "loc") (PVar "base") (PVar "fs")) (EApp (EApp (EApp (EVar "bracedAfter") (EVar "headD")) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "fieldAssignPiece")) (EApp (EApp (EVar "dottedAssigns") (EVar "base")) (EVar "fs")))))
(DTypeSig false "dottedAssigns" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "FieldAssign")))))
(DFunDef false "dottedAssigns" ((PVar "base") (PVar "fs")) (ELetGroup ((lgb "dotted" (clause ((PAs "f" (PCon "FieldAssign" (PVar "k") (PVar "v")))) (EMatch (EVar "v") (arm (PCon "ERecordUpdate" (PVar "access") (PVar "inner") PWild) ((GBool (EApp (EApp (EVar "isPathThrough") (EVar "base")) (EVar "f")))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "FieldAssign" (PVar "step") (PVar "x"))) (EApp (EApp (EVar "FieldAssign") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "step"))) (ELit (LString "")))) (EVar "x")))) (EApp (EApp (EVar "dottedAssigns") (EVar "access")) (EVar "inner")))) (arm PWild () (EListLit (EVar "f"))))))) (EApp (EApp (EDictApp "flatMap") (EVar "dotted")) (EVar "fs"))))
(DTypeSig false "fieldAssignPiece" (TyFun (TyCon "FieldAssign") (TyCon "Piece")))
(DFunDef false "fieldAssignPiece" ((PCon "FieldAssign" (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "exprSpan") (EVar "v")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 4))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "v"))))))))))
(DTypeSig false "setElemPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "setElemPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))))))
(DTypeSig false "looserThanPipe" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "looserThanPipe" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (POr (PCon "ELam" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EBinOp" (PLit (LString ":=")) PWild PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "mapKvPiece" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Piece")))
(DFunDef false "mapKvPiece" ((PTuple (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "kvSpan") (ETuple (EVar "k") (EVar "v"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "mapKvDoc") (EVar "k")) (EVar "v")))))))
(DTypeSig false "mapKvDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "mapKvDoc" ((PVar "k") (PVar "v")) (EBlock (DoLet false false (PVar "kD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "k"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "kD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "v")))))))
(DTypeSig false "interpPartDoc" (TyFun (TyCon "InterpPart") (TyCon "Doc")))
(DFunDef false "interpPartDoc" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "stringEscaped") (EVar "s"))))
(DFunDef false "interpPartDoc" ((PCon "InterpExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "inHoleRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "True"))) (DoLet false false (PVar "printed") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (DoLet false false (PVar "d") (EIf (EVar "saved") (EVar "printed") (EApp (EVar "flatDoc") (EVar "printed")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\\{")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString "}"))))))))
(DTypeSig false "stringEscaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringEscaped" ((PVar "s")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hiddenInSource")) (EApp (EVar "stringToChars") (EVar "s")))))
(DTypeSig false "sepBody" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "sepBody" ((PVar "sep") (PVar "body")) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "False")) (EVar "sep")) (EVar "body")))
(DTypeSig false "sepBodyAt" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyAt" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "sepBodyDoc") (EVar "sameLine")) (EVar "sep")) (EVar "body")))))
(DTypeSig false "sepBodyDoc" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyDoc" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EIf (EApp (EVar "isGuardsBody") (EVar "body")) (EApp (EVar "printExprBody") (EVar "body")) (EIf (EApp (EVar "isBareBlock") (EVar "body")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "printExprBody") (EVar "body"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "body")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "body")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "printExprBody") (EVar "body"))) (DoExpr (EIf (EVar "sameLine") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b")) (EApp (EApp (EVar "Alt") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "b")))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (DoLet false false (PVar "leading") (EIf (EBinOp ">" (EVar "s") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "leading")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body")))))))) (EIf (EBinOp "||" (EApp (EVar "isDelimitedBody") (EVar "body")) (EApp (EVar "appHugsLast") (EVar "body"))) (EApp (EApp (EVar "Hang") (EVar "sep")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (EIf (EVar "sameLine") (EBlock (DoLet false false (PVar "solo") (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (DoLet false false (PVar "flat") (EApp (EVar "flatDoc") (EVar "solo"))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EDictApp "flat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "solo"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EDictApp "flat"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "commentAbove" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "commentAbove" ((PVar "e")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "e")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef"))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EApp (EVar "pendingWithin") (ELit (LInt 0))) (EBinOp "-" (EVar "s") (ELit (LInt 1))))))))
(DTypeSig false "printExprBody" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printExprBody" ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DTypeSig false "stmtPiece" (TyFun (TyCon "DoStmt") (TyCon "Piece")))
(DFunDef false "stmtPiece" ((PVar "st")) (EMatch (EApp (EVar "stmtSpan") (EVar "st")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 1))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "printDoStmt") (EVar "st")))))))))
(DTypeSig false "printBlock" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Doc")))
(DFunDef false "printBlock" ((PVar "stmts")) (EApp (EVar "printBlockPieces") (EApp (EApp (EMethodRef "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DTypeSig false "printBlockPieces" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "printBlockPieces" ((PVar "pieces")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "pieces")))))
(DTypeSig false "letBlockPieces" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letBlockPieces" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "letBlockPieces") (EVar "e")))
(DFunDef false "letBlockPieces" ((PCon "EBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DFunDef false "letBlockPieces" ((PCon "ELet" (PVar "site") (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "stmtPiece") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "site"))) (EVar "$sec$s")))) (EApp (EVar "letBlockPieces") (EVar "body"))))
(DFunDef false "letBlockPieces" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letRecPieces") (EVar "binds"))) (ELam ((PVar "heads")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letBlockPieces") (EVar "body"))) (ELam ((PVar "rest")) (EApp (EMethodRef "pure") (EBinOp "++" (EVar "heads") (EVar "rest"))))))))
(DFunDef false "letBlockPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letRecPieces" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "letRecPieces" ((PCons (PCon "LetBind" (PVar "name") (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) PWild PWild) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EVar "letRecPiece") (EVar "name")) (EVar "pats")) (EVar "rhs")) (EVar "$sec$s")))) (EApp (EVar "letRecPieces") (EVar "rest"))))
(DFunDef false "letRecPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPiece" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "letRecPiece" ((PVar "name") (PVar "pats") (PVar "rhs")) (EMatch (EApp (EVar "exprSpan") (EVar "rhs")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))))))
(DTypeSig false "groupLetKeyword" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "groupLetKeyword" ((PVar "pats") (PVar "rhs")) (EMatch (ETuple (EVar "pats") (EApp (EVar "unwrapLams") (EVar "rhs"))) (arm (PTuple (PList) (PTuple (PList) PWild)) () (EApp (EVar "text") (ELit (LString "let ")))) (arm PWild () (EApp (EVar "text") (ELit (LString "let rec "))))))
(DTypeSig false "printDoStmt" (TyFun (TyCon "DoStmt") (TyCon "Doc")))
(DFunDef false "printDoStmt" ((PCon "DoBind" (PVar "pat") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EVar "printExprBody") (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "printExprBody") (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "False") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "letBindingDoc") (EVar "pat")) (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "True") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "printDoLetRec") (EVar "isMut")) (EVar "pat")) (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))
(DTypeSig false "printLetBinderPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printLetBinderPat" ((PVar "pat")) (EIf (EApp (EVar "letBinderNeedsParens") (EVar "pat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "pat"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPat") (EVar "pat"))))
(DTypeSig false "letBinderNeedsParens" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "letBinderNeedsParens" ((PCon "PAs" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLit" (PCon "LByte" PWild))) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PRng" (PCon "LByte" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "letBinderNeedsParens") (EVar "p")))
(DFunDef false "letBinderNeedsParens" (PWild) (EVar "False"))
(DTypeSig false "printDoLetRec" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))) (arm (PTuple (PVar "args") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args"))))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PVar "pat") (PVar "rhs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))
(DTypeSig false "printELet" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))))
(DFunDef false "printELet" ((PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs") (PVar "e2")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) PWild) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "let rec ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (EVar "rhs")) (EVar "e2"))) (arm (PTuple (PVar "args") (PVar "body")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args")))))) (DoExpr (EApp (EApp (EApp (EVar "letInDoc") (EVar "headD")) (EVar "body")) (EVar "e2")))))))
(DFunDef false "printELet" (PWild (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e1")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EVar "annotSuffixDoc") (EVar "ty"))))) (EVar "inner")) (EVar "e2"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EVar "printLetBinderPat") (EVar "pat")))) (EVar "e1")) (EVar "e2")))))
(DTypeSig false "letAnnotRhs" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyCon "Expr"))))))
(DFunDef false "letAnnotRhs" ((PCon "PVar" PWild PWild PWild) (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (EApp (EVar "Some") (ETuple (EVar "ty") (EVar "inner")))) (arm PWild () (EVar "None"))))
(DFunDef false "letAnnotRhs" (PWild PWild) (EVar "None"))
(DTypeSig false "letBindingDoc" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letBindingDoc" ((PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "annotSuffixDoc") (EVar "ty"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "inner"))))) (arm (PCon "None") () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))))
(DTypeSig false "annotSuffixDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "annotSuffixDoc" ((PVar "ty")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ty"))))
(DTypeSig false "letInDoc" (TyFun (TyCon "Doc") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "letInDoc" ((PVar "headD") (PVar "rhs") (PVar "e2")) (EBlock (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "soloDoc") (EVar "e2")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "e2"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "bodyD")))))))))))
(DTypeSig false "closedBefore" (TyFun (TyCon "Expr") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "closedBefore" ((PVar "e") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "docHasHardline") (EVar "d")) (EApp (EVar "endsInLayoutBlock") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EApp (EVar "endsIndentedWhenBroken") (EVar "e")) (EApp (EVar "bracketedWhenBroken") (EVar "d")) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "endsIndentedWhenBroken" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsIndentedWhenBroken" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "body")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "r")))) (arm PWild () (EVar "False"))))
(DTypeSig false "unwrapLams" (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "unwrapLams" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" (PList (PVar "pat")) (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "inner")) (EApp (EVar "unwrapLams") (EVar "body"))) (DoExpr (ETuple (EBinOp "::" (EVar "pat") (EVar "pats")) (EVar "inner"))))) (arm PWild () (ETuple (EListLit) (EVar "e")))))
(DTypeSig false "letRecInDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letRecInDoc" ((PVar "binds") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "printExprBody") (EVar "body"))) (clause ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))) (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "inner"))))))))))) (arm PWild () (EVar "inner")))))))) (EApp (EVar "go") (EVar "binds"))))
(DTypeSig false "printIf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printIf" ((PVar "c") (PVar "t") (PVar "els")) (EApp (EVar "group") (EApp (EApp (EApp (EVar "ifLadder") (EVar "c")) (EVar "t")) (EVar "els"))))
(DTypeSig false "ifLadder" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "ifLadder" ((PVar "c") (PVar "t") (PVar "els")) (EBlock (DoLet false false (PVar "condD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "c"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "printExprBody") (EVar "beforeElseDoc"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoLet false false (PVar "elseD") (EApp (EVar "ifElsePart") (EVar "els"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if ")))) (EApp (EApp (EVar "Cat") (EVar "condD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EVar "elseD"))))))))
(DTypeSig false "ifLetDoc" (TyFun (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")) (TyCon "Doc")))
(DFunDef false "ifLetDoc" ((PTuple (PVar "p") (PVar "sc") (PVar "t") (PVar "els"))) (EBlock (DoLet false false (PVar "scD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "sc"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "danglesElse") (EVar "t")) (EVar "parenDoc") (EVar "printExprBody"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))))))))))
(DTypeSig false "ifElsePart" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "ifElsePart" ((PVar "els")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "Nil") (EIf (EVar "otherwise") (EMatch (EApp (EVar "stripLocE") (EVar "els")) (arm (PCon "EIf" (PVar "c2") (PVar "t2") (PVar "e2")) () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "else ")))) (EApp (EApp (EApp (EVar "ifLadder") (EVar "c2")) (EVar "t2")) (EVar "e2"))))) (arm PWild () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ifBranch" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "ifBranch" ((PVar "kw") (PVar "b")) (EApp (EApp (EApp (EVar "ifBranchOf") (EVar "kw")) (EVar "b")) (EVar "printExprBody")))
(DTypeSig false "ifBranchOf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchOf" ((PVar "kw") (PVar "b") (PVar "print")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchDoc") (EVar "kw")) (EVar "b")) (EDictApp "print")))))
(DTypeSig false "ifBranchDoc" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchDoc" ((PVar "kw") (PVar "b") (PVar "print")) (EIf (EApp (EVar "isBareBlock") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "printExprBody") (EVar "b"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "b")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "b")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printExprBody") (EVar "b")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "b")) (ELam (PWild) (EApp (EDictApp "print") (EVar "b"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "beforeElseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "beforeElseDoc" ((PVar "b")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "printExprBody") (EVar "b"))) (DoExpr (EIf (EApp (EVar "danglesElse") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString "("))))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString ")")))))) (EVar "d")))))
(DTypeSig false "danglesElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "danglesElse" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild (PVar "els")) () (EBinOp "||" (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "danglesElse") (EVar "els")))) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "danglesElse") (EVar "r"))) (arm PWild () (EVar "False"))))
(DTypeSig false "printMatch" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc"))))
(DFunDef false "printMatch" ((PVar "sc") (PVar "arms")) (EBlock (DoLet false false (PCon "Span" (PVar "s") PWild (PVar "en") PWild) (EApp (EVar "exprSpan") (EVar "sc"))) (DoLet false false (PVar "mk") (ELam (PWild) (EApp (EVar "matchScrutineeDoc") (EVar "sc")))) (DoLet false false (PVar "scD") (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EApp (EApp (EVar "withinBrackets") (EVar "en")) (EVar "mk")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "withBound") (EVar "s")) (EVar "mk")))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "match ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EVar "printMatchArms") (EVar "arms")))))))
(DTypeSig false "matchScrutineeDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "matchScrutineeDoc" ((PVar "sc")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "sc"))) (DoLet false false (PVar "wrapped") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")")))))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "exprPrec") (EVar "sc")) (EVar "precAtom")) (EVar "d") (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EIf (EApp (EVar "appHugsLast") (EVar "sc")) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped")) (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EVar "d") (EVar "wrapped"))) (EBlock (DoLet false false (PVar "flat") (EApp (EVar "renderFlat") (EVar "d"))) (DoExpr (EIf (EApp (EVar "hugsPerLineLiteral") (EVar "sc")) (EApp (EApp (EApp (EVar "AltBelow") (EBinOp "+" (EApp (EVar "stringLength") (ELit (LString "match "))) (EApp (EVar "stringLength") (EDictApp "flat")))) (EApp (EVar "text") (EDictApp "flat"))) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped"))) (EApp (EApp (EVar "Alt") (EApp (EVar "text") (EDictApp "flat"))) (EVar "wrapped"))))))))))
(DTypeSig false "hugsPerLineLiteral" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hugsPerLineLiteral" ((PVar "e")) (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EDictApp "any") (EVar "breaksPerLine")) (EApp (EVar "last") (EVar "args")))))))
(DTypeSig false "breaksPerLine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "breaksPerLine" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "EArrayLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "ETuple" (PVar "es")) () (EApp (EVar "several") (EVar "es"))) (arm (PCon "ERecordCreate" PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "ERecordUpdate" PWild (PVar "fs") PWild) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EVariantUpdate" PWild PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EMapLit" PWild (PVar "kvs")) () (EApp (EVar "isNonEmptyL") (EVar "kvs"))) (arm (PCon "ESetLit" PWild (PVar "es")) () (EApp (EVar "isNonEmptyL") (EVar "es"))) (arm PWild () (EVar "False"))))
(DTypeSig false "severalPerLine" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "severalPerLine" ((PVar "es")) (EBinOp "&&" (EApp (EVar "several") (EVar "es")) (EApp (EVar "not") (EApp (EVar "isFillable") (EVar "es")))))
(DTypeSig false "several" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "several" ((PCons PWild (PCons PWild PWild))) (EVar "True"))
(DFunDef false "several" (PWild) (EVar "False"))
(DTypeSig false "docHasHardline" (TyFun (TyCon "Doc") (TyCon "Bool")))
(DFunDef false "docHasHardline" ((PCon "Hardline")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "BlankLine")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "LineComment" PWild)) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "Cat" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "docHasHardline") (EVar "a")) (EApp (EVar "docHasHardline") (EVar "b"))))
(DFunDef false "docHasHardline" ((PCon "Nest" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Group" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "docHasHardline") (EVar "b")))
(DFunDef false "docHasHardline" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Whole" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Hang" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Fill" PWild (PVar "ds"))) (EApp (EApp (EDictApp "any") (EVar "docHasHardline")) (EVar "ds")))
(DFunDef false "docHasHardline" ((POr (PCon "Nil") (PCon "Text" PWild) (PCon "Line") (PCon "Softline"))) (EVar "False"))
(DTypeSig false "armPiece" (TyFun (TyCon "Arm") (TyCon "Piece")))
(DFunDef false "armPiece" ((PVar "arm")) (EMatch (EApp (EVar "armSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 0))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "matchArmDoc") (EVar "arm")))))))))
(DTypeSig false "unitStartsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "unitStartsRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setUnitStarts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setUnitStarts" ((PVar "ps")) (EApp (EApp (EVar "$setRef") (EVar "unitStartsRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpUnit")) (EVar "ps")))))
(DTypeSig false "cmpUnit" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpUnit" ((PTuple (PVar "k1") (PVar "l1") (PVar "c1")) (PTuple (PVar "k2") (PVar "l2") (PVar "c2"))) (EIf (EBinOp "/=" (EVar "k1") (EVar "k2")) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")) (EApp (EApp (EVar "cmpPos") (ETuple (EVar "l1") (EVar "c1"))) (ETuple (EVar "l2") (EVar "c2")))))
(DTypeSig false "unitUpperBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "unitUpperBound" ((PVar "arr") (PTuple (PVar "kind") (PVar "line") (PVar "col"))) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "k") (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "k") (EVar "kind")) (EBinOp "&&" (EBinOp "==" (EVar "k") (EVar "kind")) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<=" (EVar "c") (EVar "col")))))))) (EVar "arr")))
(DTypeSig false "unitStartAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitStartAt" ((PVar "kind") (PVar "line") (PVar "col")) (EIf (EBinOp "==" (EVar "line") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EVar "col")))) (DoExpr (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col"))))))))))
(DTypeSig false "unitEndAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitEndAfter" ((PVar "kind") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EBinOp "-" (EVar "col") (ELit (LInt 1)))))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col")))))))))
(DTypeSig false "printMatchArms" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc")))
(DFunDef false "printMatchArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EMethodRef "map") (EVar "armPiece")) (EVar "arms"))))))
(DTypeSig false "matchArmDoc" (TyFun (TyCon "Arm") (TyCon "Doc")))
(DFunDef false "matchArmDoc" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "guardsD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "matchGuardsDoc") (EVar "guards"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "printPatArm") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EVar "guardsD")) (EApp (EVar "armBodyDoc") (EVar "body")))))))
(DTypeSig false "armBodyDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "armBodyDoc" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "whereArmDoc") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body")))))
(DTypeSig false "whereArmDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "whereArmDoc" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "bodyD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "inner"))))) (DoExpr (EMatch (EApp (EVar "exprSpan") (EVar "inner")) (arm (PCon "Span" PWild PWild (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec"))))) (DoLet false false (PVar "headD") (EIf (EApp (EVar "not") (EApp (EVar "docHasHardline") (EVar "bodyD"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString " => ")) (EApp (EVar "renderFlat") (EVar "bodyD")))) (EIf (EApp (EVar "endsInLayoutBlock") (EVar "inner")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => (")))) (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EVar "bodyD"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))))
(DTypeSig false "endsInLayoutBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsInLayoutBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EIf" PWild (PVar "t") (PVar "els")) () (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "endsInLayoutBlock") (EVar "t")) (EApp (EVar "endsInLayoutBlock") (EVar "els")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "r"))) (arm (POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EApp" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EStringInterp" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild)) () (EVar "False"))))
(DTypeSig false "matchGuardsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Doc")))
(DFunDef false "matchGuardsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "matchGuardsDoc" ((PVar "guards")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " if ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "guardDoc")) (EVar "guards")))))
(DTypeSig false "guardDoc" (TyFun (TyCon "Guard") (TyCon "Doc")))
(DFunDef false "guardDoc" ((PCon "GBool" (PVar "g"))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))
(DFunDef false "guardDoc" ((PCon "GBind" (PVar "gp") (PVar "g"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "gp"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))))
(DTypeSig false "condExprDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "condExprDoc" ((PVar "c")) (EMatch (EApp (EVar "stripLocE") (EVar "c")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EIf" PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELet" PWild PWild PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELetGroup" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EAnnot" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EDo" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELam" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm PWild () (EApp (EApp (EVar "closedBefore") (EVar "c")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "c"))))))
(DTypeSig false "guardArmPiece" (TyFun (TyCon "GuardArm") (TyCon "Piece")))
(DFunDef false "guardArmPiece" ((PVar "arm")) (EMatch (EApp (EVar "guardArmSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "guardArmDoc") (EVar "arm")))))))
(DTypeSig false "printGuardArms" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Doc")))
(DFunDef false "printGuardArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EMethodRef "map") (EVar "guardArmPiece")) (EVar "arms"))))))
(DTypeSig false "guardArmDoc" (TyFun (TyCon "GuardArm") (TyCon "Doc")))
(DFunDef false "guardArmDoc" ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "hd") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "guardDoc")) (EVar "guards"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "hd")) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))
(DTypeSig false "printBinOp" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printBinOp" ((PVar "e")) (EBlock (DoLet false false (PVar "op") (EApp (EVar "topOp") (EVar "e"))) (DoLet false false (PVar "prec") (EApp (EVar "binopPrec") (EVar "op"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precAssign") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "sepBody") (ELit (LString " :="))) (EVar "r")))) (arm PWild () (EVar "Nil"))) (EBlock (DoLet false false (PVar "ra") (EApp (EVar "isRightAssoc") (EVar "op"))) (DoLet false false (PVar "headPrec") (EIf (EVar "ra") (EBinOp "+" (EVar "prec") (ELit (LInt 1))) (EVar "prec"))) (DoLet false false (PVar "rightPrec") (EBinOp "+" (EVar "prec") (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PVar "rights")) () (EBlock (DoLet false false (PVar "headPiece") (EMatch (EApp (EVar "exprSpan") (EVar "head")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printOperand") (EVar "headPrec")) (EVar "head"))))))) (DoLet false false (PVar "ps") (EBinOp "::" (EVar "headPiece") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "rightPiece") (EVar "rightPrec")) (EVar "r")))) (EVar "rights")))) (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "joinLine") (EVar "outs"))))))))))))))
(DTypeSig false "topOp" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "topOp" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EVar "op")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "rightPiece" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "Expr")) (TyCon "Piece"))))
(DFunDef false "rightPiece" ((PVar "rightPrec") (PTuple (PVar "o") (PVar "r"))) (EMatch (EApp (EVar "exprSpan") (EVar "r")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "o"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "printOperand") (EVar "rightPrec")) (EVar "r")))))))))
(DTypeSig false "printOperand" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printOperand" ((PVar "prec") (PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))
(DTypeSig false "collectChain" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))))))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EIf (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EVar "acc")) (EVar "e")) (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EIf (EBinOp "/=" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (ETuple (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf")) (EVar "acc")) (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (ETuple (EVar "l") (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EBinOp "::" (ETuple (EVar "op") (EVar "r")) (EVar "acc"))) (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "collectChain" (PWild (PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig false "rightSpine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr")))))))
(DFunDef false "rightSpine" ((PVar "prec") (PVar "opBefore") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") (PVar "l2") (PVar "r2") PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EVar "isRightAssoc") (EVar "op"))) (EBinOp "::" (ETuple (EVar "opBefore") (EVar "l2")) (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r2"))) (EListLit (ETuple (EVar "opBefore") (EVar "e"))))) (arm PWild () (EListLit (ETuple (EVar "opBefore") (EVar "e"))))))
(DTypeSig false "printAppSpine" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printAppSpine" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PList)) () (EApp (EApp (EVar "printExpr") (EVar "precApp")) (EVar "head"))) (arm (PTuple (PVar "head") (PVar "args")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "head"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EBlock (DoLet false false (PVar "initOuts") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EApp (EVar "initList") (EVar "args"))))) (DoLet false false (PVar "initDocs") (EApp (EApp (EMethodRef "map") (EVar "pieceOutDoc")) (EVar "initOuts"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EMatch (EApp (EApp (EApp (EVar "lastArgDocs") (EVar "head")) (EApp (EApp (EVar "argBefore") (EVar "head")) (EVar "args"))) (EVar "lastArg")) (arm (PTuple (PVar "openD") (PVar "closedD")) () (EBlock (DoLet false false (PVar "explode") (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EBinOp "++" (EVar "initDocs") (EListLit (EVar "closedD")))))))) (DoLet false false (PVar "hug") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "Whole") (EVar "d"))))) (EVar "initDocs")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "openD"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Alt") (EVar "hug")) (EVar "explode")))))))) (arm (PCon "None") () (EVar "headD"))))) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EApp (EApp (EMethodRef "map") (EVar "pieceOutDoc")) (EVar "outs"))))))))))))))
(DTypeSig false "argLines" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "argLines" ((PVar "head") (PVar "args") (PVar "docs")) (ELetGroup ((lgb "freeLines" (clause () (EUnOp "!" (EVar "bracketedRef")))) (lgb "tight" (clause ((PVar "arg")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "freeLines")) (EApp (EVar "isTightNegLitArg") (EVar "arg"))) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))))) (lgb "argLine" (clause ((PVar "arg") (PVar "d")) (EApp (EApp (EVar "Cat") (EIf (EApp (EVar "tight") (EVar "arg")) (EApp (EVar "text") (ELit (LString " "))) (EVar "Line"))) (EVar "d"))))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "zipWith") (EVar "argLine")) (EVar "args")) (EVar "docs")))))
(DTypeSig false "argBefore" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "argBefore" ((PVar "head") (PVar "args")) (EApp (EApp (EVar "optionOr") (EVar "head")) (EApp (EVar "last") (EApp (EVar "initList") (EVar "args")))))
(DTypeSig false "lastArgDocs" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "Doc") (TyCon "Doc"))))))
(DFunDef false "lastArgDocs" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "stripLocE") (EVar "arg")) (arm (PCon "ELam" (PVar "pats") (PVar "body")) () (EBlock (DoLet false false (PVar "patsD") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (DoLet false false (PVar "bodyPart") (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))) (DoLet false false (PVar "openD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "openBody") (EVar "bodyPart"))) (EApp (EVar "text") (ELit (LString ")"))))))) (DoLet false false (PVar "closedD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EVar "bodyPart")) (EApp (EVar "text") (ELit (LString ")"))))))) (DoExpr (ETuple (EVar "openD") (EVar "closedD"))))) (arm PWild () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg"))) (DoExpr (ETuple (EApp (EVar "openDoc") (EVar "d")) (EVar "d")))))))
(DTypeSig false "openBody" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openBody" ((PCon "Cat" (PVar "s") (PCon "Group" (PVar "g")))) (EApp (EApp (EVar "Cat") (EVar "s")) (EVar "g")))
(DFunDef false "openBody" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")))
(DFunDef false "openBody" ((PVar "d")) (EVar "d"))
(DTypeSig false "openDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openDoc" ((PCon "Group" (PVar "d"))) (EVar "d"))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PCon "Group" (PVar "d")) (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PVar "d") (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PVar "d")) (EVar "d"))
(DTypeSig false "argPieceAt" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "argPieceAt" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "exprSpan") (EVar "arg")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg")))))))
(DTypeSig false "argPiecesIndexed" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "argPiecesIndexed" ((PVar "head") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "before") (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "argPieceAt") (EVar "head")) (EVar "before")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "a")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "head")) (EVar "args"))))
(DTypeSig false "appArgDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "appArgDoc" ((PVar "head") (PVar "before") (PVar "x")) (EIf (EApp (EApp (EVar "ctorArgNeedsParens") (EVar "before")) (EVar "x")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "x"))) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EBinOp "&&" (EApp (EVar "isTightNegLitArg") (EVar "x")) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EIf (EApp (EVar "isTightDerefArg") (EVar "x")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "x"))))))
(DTypeSig false "ctorArgNeedsParens" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "ctorArgNeedsParens" ((PVar "before") (PVar "arg")) (EBinOp "&&" (EApp (EVar "isBareCtorHead") (EVar "before")) (EApp (EVar "isBraceGlueArg") (EVar "arg"))))
(DTypeSig false "isBareCtorHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareCtorHead" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "c")) () (EApp (EVar "isCtorLikeName") (EVar "c"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isCtorLikeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorLikeName" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig false "isBraceGlueArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBraceGlueArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isTightDerefArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightDerefArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PLit (LString "!")) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isTightNegLitArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightNegLitArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm PWild () (EVar "False"))))
(DTypeSig false "headIsNumericHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "headIsNumericHead" ((PCon "ENumLit" PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LU64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LI64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" (PWild) (EVar "False"))
(DTypeSig false "collectApp" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "collectApp" ((PVar "acc") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "collectApp") (EBinOp "::" (EVar "x") (EVar "acc"))) (EVar "f")))
(DFunDef false "collectApp" ((PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "collectApp") (EVar "acc")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectApp" ((PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig false "printDefRhs" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printDefRhs" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "EGuards" (PVar "arms")) () (EApp (EVar "printGuardArms") (EVar "arms"))) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "printWhere") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))
(DTypeSig false "printWhere" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printWhere" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "whereLine") (EApp (EApp (EVar "whereKeywordLine") (EVar "binds")) (EVar "inner"))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "withBound") (EVar "whereLine")) (ELam (PWild) (EIf (EApp (EVar "isGuardsBody") (EVar "inner")) (EApp (EVar "printGuardArms") (EApp (EVar "guardArmsOf") (EVar "inner"))) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "True")) (ELit (LString " ="))) (EVar "inner")))))) (DoLet false false (PVar "above") (EIf (EBinOp ">" (EVar "whereLine") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "whereLine")) (EListLit))) (DoLet false false (PVar "aboveD") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "above")))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "aboveD")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "where")))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))
(DTypeSig false "whereKeywordLine" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Int"))))
(DFunDef false "whereKeywordLine" ((PCons (PCon "LetBind" PWild (PCons (PVar "clause") PWild) PWild PWild) PWild) (PVar "inner")) (EMatch (ETuple (EApp (EVar "clauseSpan") (EVar "clause")) (EApp (EVar "exprSpan") (EVar "inner"))) (arm (PTuple (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) (PCon "Span" PWild PWild (PVar "bodyEnd") PWild)) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "first") (PVar "firstCol")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 5))) (EVar "first")) (EVar "firstCol")) (arm (PTuple (PVar "line") (PVar "col")) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "first")) (EBinOp "==" (EVar "col") (EVar "firstCol")))) (EBinOp "<" (EVar "line") (EVar "bodyEnd"))) (ELit (LInt 0)) (EVar "line")))))))))
(DFunDef false "whereKeywordLine" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "guardArmsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsOf" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" (PVar "arms")) () (EVar "arms")) (arm PWild () (EListLit))))
(DTypeSig false "letGroupClauses" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupClauses" ((PVar "bindings")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EVar "clausePieces") (EVar "bindings"))))))
(DTypeSig false "clausePieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Piece"))))
(DFunDef false "clausePieces" ((PList)) (EListLit))
(DFunDef false "clausePieces" ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "clausePiece") (EVar "name")) (EVar "c")))) (EVar "clauses")) (EApp (EVar "clausePieces") (EVar "rest"))))
(DTypeSig false "clausePiece" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Piece"))))
(DFunDef false "clausePiece" ((PVar "name") (PCon "FunClause" (PVar "pats") (PVar "rhs"))) (EMatch (EApp (EVar "clauseSpan") (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "rhs"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "rhs"))))))))))
(DTypeSig false "printUsePath" (TyFun (TyCon "UsePath") (TyFun (TyCon "Bool") (TyCon "Doc"))))
(DFunDef false "printUsePath" ((PCon "UseName" (PVar "names")) PWild) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names"))))
(DFunDef false "printUsePath" ((PCon "UseGroup" (PVar "names") (PVar "members")) (PVar "forced")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "pieceAt") (EApp (EVar "useMemberLoc") (EVar "m"))) (ELam (PWild) (EApp (EVar "useMemberDoc") (EVar "m")))))) (EVar "members"))) (DoLet false false (PVar "close") (EBinOp "-" (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))) (ELit (LInt 1)))) (DoLet false false (PVar "body") (EIf (EBinOp "||" (EVar "forced") (EApp (EVar "anyCommented") (EVar "pieces"))) (EApp (EApp (EVar "withinBrackets") (EVar "close")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "{"))) (ELit (LString "}"))) (EVar "forced")) (EVar "pieces")))) (EApp (EApp (EApp (EVar "filledDocs") (ELit (LString "{"))) (ELit (LString "}"))) (EApp (EApp (EMethodRef "map") (EVar "useMemberDoc")) (EVar "members"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EVar "body"))))))
(DFunDef false "printUsePath" ((PCon "UseWild" (PVar "names")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EVar "text") (ELit (LString ".*")))))
(DFunDef false "printUsePath" ((PCon "UseAlias" (PVar "names") (PVar "alias")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " as ")))) (EApp (EVar "text") (EVar "alias")))))
(DTypeSig false "pieceAt" (TyFun (TyCon "Loc") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Piece"))))
(DFunDef false "pieceAt" ((PCon "Loc" PWild (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) (PVar "doc")) (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "doc")))
(DTypeSig false "useMemberDoc" (TyFun (TyCon "UseMember") (TyCon "Doc")))
(DFunDef false "useMemberDoc" ((PCon "UseMember" (PVar "n") (PVar "allCtors") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "base") (EIf (EVar "allCtors") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "text") (ELit (LString "(..)")))) (EApp (EVar "text") (EVar "n")))) (DoExpr (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "Cat") (EVar "base")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))) (arm (PCon "None") () (EVar "base"))))))
(DTypeSig false "printVariant" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyCon "Doc"))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys"))))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EVar "binders")) (EVar "fields")) (EVar "nameOmitted")) (EListLit)))
(DTypeSig false "bindersDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Doc")))
(DFunDef false "bindersDoc" ((PList)) (EVar "Nil"))
(DFunDef false "bindersDoc" ((PVar "binders")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EApp (EVar "ctorBindersSurface") (EVar "binders")))))
(DTypeSig false "padBindersP" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBindersP" ((PList) PWild) (EListLit))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit))))
(DTypeSig false "recordVariantDoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))))
(DFunDef false "recordVariantDoc" ((PVar "name") (PVar "binders") (PVar "fields") (PVar "nameOmitted") (PVar "derives")) (EBlock (DoLet false false (PVar "namePart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString "{"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {"))))))) (DoLet false false (PVar "sep") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Line"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "namePart")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EVar "sep")) (EApp (EApp (EMethodRef "map") (EVar "fieldTyDoc")) (EVar "fields")))) (EVar "trailingCommaDoc"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "}")))) (EApp (EVar "derivesInline") (EVar "derives"))))))))))
(DTypeSig false "fieldTyDoc" (TyFun (TyCon "Field") (TyCon "Doc")))
(DFunDef false "fieldTyDoc" ((PCon "Field" (PVar "fn") (PVar "ft"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "fn"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ft")))))
(DTypeSig true "printNamedFieldData" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyCon "Bool") (TyCon "Doc"))))))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PList (PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PVar "binders")) (PVar "derives") (PVar "derivesOwnLine")) (EBlock (DoLet false false (PVar "eqPart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString " = {"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "cname"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {")))))))) (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EVar "eqPart"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "fieldTyDoc") (EVar "f"))) (EApp (EVar "text") (ELit (LString ","))))))) (EVar "fields"))))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "}")))))) (DoLet false false (PVar "derivesD") (EIf (EBinOp "&&" (EVar "derivesOwnLine") (EApp (EVar "isNonEmptyL") (EVar "derives"))) (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))) (EApp (EVar "derivesInline") (EVar "derives")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EVar "derivesD")))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") PWild) (EApp (EVar "printDecl") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dDataUnresolved") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives"))))
(DTypeSig false "tyParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Doc"))))
(DFunDef false "tyParamsDoc" ((PVar "params") (PVar "kinds")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "w"))))) (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds")))))
(DTypeSig false "printDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "printDerives" ((PList)) (EVar "Nil"))
(DFunDef false "printDerives" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "deriving (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "deriveRefName")) (EVar "derives"))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "visPrefix" (TyFun (TyCon "DataVis") (TyCon "Doc")))
(DFunDef false "visPrefix" ((PCon "VisPublic")) (EApp (EVar "text") (ELit (LString "public export "))))
(DFunDef false "visPrefix" ((PCon "VisAbstract")) (EApp (EVar "text") (ELit (LString "export "))))
(DFunDef false "visPrefix" ((PCon "VisPrivate")) (EVar "Nil"))
(DTypeSig false "dataBodyDoc" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))
(DFunDef false "dataBodyDoc" ((PVar "vs0") (PVar "arg10") (PVar "derives")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EVar "derivesInline") (EVar "derives"))) (clause ((PList (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PList))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EListLit)) (EVar "fields")) (EVar "nameOmitted")) (EVar "derives")))) (clause ((PList (PVar "v")) (PList (PVar "b"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))) (clause ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " "))))) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "vb")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " | "))))) (EApp (EApp (EVar "printVariant") (EApp (EVar "snd") (EVar "vb"))) (EApp (EVar "fst") (EVar "vb")))))) (EApp (EApp (EVar "zipL") (EVar "vs")) (EVar "bs"))))) (EApp (EVar "derivesLineOrInline") (EVar "derives")))))))) (clause ((PVar "vs") (PList)) (EApp (EApp (EVar "go") (EVar "vs")) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (EApp (EApp (EVar "go") (EVar "vs0")) (EVar "arg10"))))
(DTypeSig false "derivesInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig false "derivesLineOrInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesLineOrInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesLineOrInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig true "printDataDeclCommented" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc"))))))))))
(DFunDef false "printDataDeclCommented" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") (PVar "vcomments")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "variantDocs") (EApp (EApp (EApp (EVar "dataVariantDocsCommented") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "vcomments"))) (DoLet false false (PVar "deriveDoc") (EIf (EApp (EVar "isEmptyL") (EVar "derives")) (EVar "Nil") (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "variantDocs")) (EVar "deriveDoc")))))))
(DTypeSig false "commentLinesDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "commentLinesDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "trailingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "trailingCommentsDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "  ")))) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "variantCommentedDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Doc")))))
(DFunDef false "variantCommentedDoc" ((PVar "binders") (PVar "v") (PTuple (PVar "leading") (PVar "trailing"))) (EApp (EApp (EVar "Cat") (EApp (EVar "commentLinesDoc") (EVar "leading"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printVariant") (EVar "binders")) (EVar "v"))) (EApp (EVar "trailingCommentsDoc") (EVar "trailing")))))))
(DTypeSig false "dataVariantDocsCommented" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc")))))
(DFunDef false "dataVariantDocsCommented" ((PList) PWild PWild) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" (PWild PWild (PList)) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" ((PCons (PVar "v") (PVar "vs")) (PVar "binders") (PCons (PVar "vc") (PVar "vcs"))) (EBlock (DoLet false false (PTuple (PVar "b") (PVar "bs")) (EMatch (EVar "binders") (arm (PCons (PVar "b0") (PVar "rest")) () (ETuple (EVar "b0") (EVar "rest"))) (arm (PList) () (ETuple (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc"))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs")))))))))
(DTypeSig false "map2VariantComment" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Doc"))))))
(DFunDef false "map2VariantComment" ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs")) (PCons (PVar "vc") (PVar "vcs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc")) (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs"))))
(DFunDef false "map2VariantComment" (PWild PWild PWild) (EListLit))
(DTypeSig false "valueExportPrefix" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "valueExportPrefix" ((PVar "pub")) (EIf (EVar "pub") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "export")))) (EVar "Hardline")) (EVar "Nil")))
(DTypeSig false "defHeader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc"))))
(DFunDef false "defHeader" ((PVar "n") (PVar "pats")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))
(DTypeSig false "importForcedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "importForcedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "setImportForced" (TyFun (TyCon "Bool") (TyCon "Unit")))
(DFunDef false "setImportForced" ((PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "importForcedRef")) (EVar "b")))
(DTypeSig false "externBindDoc" (TyFun (TyCon "ExternBind") (TyCon "Doc")))
(DFunDef false "externBindDoc" ((PVar "b")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "bind ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "ebHost"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStringLit") (EFieldAccess (EVar "b") "ebSymbol")))) (ELit (LString "")))))))
(DTypeSig true "printDecl" (TyFun (TyCon "Decl") (TyCon "Doc")))
(DFunDef false "printDecl" ((PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "t"))))))
(DFunDef false "printDecl" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n")) (rf "edTy" (PVar "t")) (rf "edBinds" (PVar "bs"))) true))) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "sigTypeDoc") (EVar "t"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "externBindDoc")) (EVar "bs")))))))))
(DFunDef false "printDecl" ((PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "pats") (PVar "body") PWild PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DFunDef false "printDecl" ((PCon "DLetGroup" (PVar "pub") (PVar "bindings"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EVar "letGroupDecl") (EVar "bindings"))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataExtern" (PCon "True"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EApp (EVar "dataBodyDoc") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "derives")))))))
(DFunDef false "printDecl" ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "type ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printType") (EVar "rhs"))))))))
(DFunDef false "printDecl" ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "newtype ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "con"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "fty"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))))))
(DFunDef false "printDecl" ((PRec "DInterface" ((rf "pub" None) (rf "def" None) (rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EIf (EVar "def") (EApp (EVar "text") (ELit (LString "default "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "interface ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "typarams")) (EVar "typaramKinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "superDoc") (EVar "supers"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodPiece")) (EVar "methods"))))))))))))
(DFunDef false "printDecl" ((PRec "DImpl" ((rf "pub" None) (rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "impl ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "implHead") (EVar "iface")) (EVar "tys"))) (EApp (EApp (EVar "Cat") (EApp (EVar "reqsDoc") (EVar "reqs"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EMethodRef "map") (EVar "implMethodPiece")) (EVar "methods"))))))))))
(DFunDef false "printDecl" ((PCon "DUse" (PVar "pub") (PVar "path") PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "import ")))) (EApp (EApp (EVar "printUsePath") (EVar "path")) (EUnOp "!" (EVar "importForcedRef"))))))
(DFunDef false "printDecl" ((PCon "DEffect" (PVar "pub") (PVar "name") (PVar "domain") (PVar "axes") PWild PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "effDeclHead") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "effDomainDoc") (EVar "domain"))) (EApp (EVar "effAxesDoc") (EVar "axes"))))))
(DFunDef false "printDecl" ((PCon "DProp" (PVar "pub") (PVar "propName") (PVar "propParams") PWild (PVar "propBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "prop ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "propName")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "propParamDoc")) (EVar "propParams")))) (EApp (EVar "printDefRhs") (EVar "propBody")))))))
(DFunDef false "printDecl" ((PCon "DTest" (PVar "pub") (PVar "testName") PWild (PVar "testBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "test ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "testName")))) (EApp (EVar "printDefRhs") (EVar "testBody"))))))
(DFunDef false "printDecl" ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "attrDoc")) (EVar "attrs")))) (EApp (EVar "printDecl") (EVar "inner"))))
(DTypeSig false "methodsBlock" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "methodsBlock" ((PVar "ps")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "ps")))))
(DTypeSig false "propParamDoc" (TyFun (TyCon "PropParam") (TyCon "Doc")))
(DFunDef false "propParamDoc" ((PCon "PropParam" (PVar "x") PWild PWild (PVar "ty"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString ")")))))
(DTypeSig false "attrDoc" (TyFun (TyCon "Attr") (TyCon "Doc")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "None"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@deprecated")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "Some" (PVar "msg")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (ELit (LString "@deprecated ")) (EApp (EVar "escStringLit") (EVar "msg"))))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@inline")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrMustUse")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@must_use")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrNoInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@noinline")))) (EVar "Hardline")))
(DTypeSig false "letGroupDecl" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupDecl" ((PVar "bindings")) (EBlock (DoLet false false (PVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "True")) (EVar "bindings"))) (DoExpr (EApp (EVar "concatD") (EVar "docs")))))
(DTypeSig false "letGroupDeclGo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Doc")))))
(DFunDef false "letGroupDeclGo" (PWild (PList)) (EListLit))
(DFunDef false "letGroupDeclGo" ((PVar "first") (PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "first")) (EVar "name")) (EVar "clauses"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "docs") (PVar "nextFirst")) () (EBinOp "++" (EVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "nextFirst")) (EVar "rest"))))))))
(DTypeSig false "letGroupBindClauses" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Bool"))))))
(DFunDef false "letGroupBindClauses" ((PVar "first") PWild (PList)) (ETuple (EListLit) (EVar "first")))
(DFunDef false "letGroupBindClauses" ((PVar "first") (PVar "name") (PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "letGroupDeclClause") (EVar "first")) (EVar "name")) (EVar "c"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "False")) (EVar "name")) (EVar "cs"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "rest") (PVar "lastFirst")) () (ETuple (EBinOp "::" (EVar "d") (EVar "rest")) (EVar "lastFirst")))))))
(DTypeSig false "letGroupDeclClause" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Doc")))))
(DFunDef false "letGroupDeclClause" ((PVar "first") (PVar "name") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EIf (EVar "first") (EApp (EVar "text") (ELit (LString "let rec "))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "with ")))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DTypeSig false "superDoc" (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyCon "Doc")))
(DFunDef false "superDoc" ((PList)) (EVar "Nil"))
(DFunDef false "superDoc" ((PVar "supers")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "oneSuper")) (EVar "supers")))))
(DTypeSig false "oneSuper" (TyFun (TyCon "Super") (TyCon "Doc")))
(DFunDef false "oneSuper" ((PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "p"))))) (EVar "ps")))))
(DTypeSig false "ifaceMethodPiece" (TyFun (TyCon "IfaceMethod") (TyCon "Piece")))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "l"))) (EMatch (EVar "l") (arm (PCon "Some" (PVar "loc")) () (EMatch (EApp (EVar "locSpan") (EVar "loc")) (arm (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) () (EMatch (EApp (EApp (EApp (EVar "unitEndAfter") (ELit (LInt 6))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l")))))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l"))))))))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "l"))) (EBlock (DoLet false false (PVar "nameSpan") (EApp (EApp (EVar "optionOr") (EVar "noSpan")) (EApp (EApp (EMethodRef "map") (EVar "locSpan")) (EVar "l")))) (DoExpr (EMatch (EApp (EApp (EVar "mergeSpan") (EVar "nameSpan")) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EVar "clauses")))) (EVar "l"))))))))))
(DTypeSig false "ifaceMethodDoc" (TyFun (TyCon "IfaceMethod") (TyCon "Doc")))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "ty")))))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "sepBy") (EVar "Hardline")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))))) (EVar "clauses"))))
(DTypeSig false "implHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Doc"))))
(DFunDef false "implHead" ((PVar "iface") (PVar "tys")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys")))))
(DTypeSig false "reqsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Doc")))
(DFunDef false "reqsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "reqsDoc" ((PVar "reqs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "oneReq")) (EVar "reqs")))))
(DTypeSig false "oneReq" (TyFun (TyCon "Require") (TyCon "Doc")))
(DFunDef false "oneReq" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "args")))))
(DTypeSig false "implMethodPiece" (TyFun (TyCon "ImplMethod") (TyCon "Piece")))
(DFunDef false "implMethodPiece" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 2))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "implMethodDoc") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "pats")) (EVar "body"))))))))))
(DTypeSig false "implMethodDoc" (TyFun (TyCon "ImplMethod") (TyCon "Doc")))
(DFunDef false "implMethodDoc" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))
(DTypeSig true "ppTy" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTy" ((PVar "t")) (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))
(DTypeSig false "ppTyPrec" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ppTyPrec" (PWild (PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EApp (EVar "tyConSurface") (EVar "s")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyVar" (PVar "s"))) (EVar "s"))
(DFunDef false "ppTyPrec" (PWild (PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyPrec") (ELit (LInt 0)))) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "x")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "b")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail"))) (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "csStr") (EMatch (EVar "cs") (arm (PList (PVar "c")) () (EApp (EVar "ppConstr") (EVar "c"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppConstr")) (EVar "cs")))) (ELit (LString ")")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "csStr"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))))))
(DTypeSig false "ppEffInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInside" ((PVar "effs") (PList)) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppEffAtom")) (EVar "effs"))))
(DFunDef false "ppEffInside" ((PList) (PVar "tails")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))
(DFunDef false "ppEffInside" ((PVar "effs") (PVar "tails")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppEffAtom")) (EVar "effs"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ""))))
(DTypeSig false "ppEffAtom" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtom" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a")))
(DTypeSig false "effDomainDoc" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "effDomainDoc" ((PCon "None")) (EVar "Nil"))
(DFunDef false "effDomainDoc" ((PCon "Some" (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "d"))))
(DTypeSig false "effDeclHead" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "effDeclHead" ((PCon "True")) (EApp (EVar "text") (ELit (LString "export effect "))))
(DFunDef false "effDeclHead" ((PCon "False")) (EApp (EVar "text") (ELit (LString "effect "))))
(DTypeSig false "ppConstr" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstr" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EIf (EApp (EVar "isEmptyL") (EVar "args")) (EVar "iface") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyPrec") (ELit (LInt 2)))) (EVar "args"))))) (ELit (LString "")))))
(DTypeSig true "exprToString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToString" ((PVar "e")) (EApp (EVar "render") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))))
(DTypeSig true "exprToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "exprToString") (EVar "e"))))
(DTypeSig true "defRhsToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "defRhsToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "render") (EApp (EVar "printDefRhs") (EVar "e")))))
(DTypeSig false "spellGenerated" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "spellGenerated" ((PVar "text")) (EBlock (DoLet false false (PTuple (PVar "pieces") (PVar "rest")) (EApp (EVar "generatedPieces") (EVar "text"))) (DoLet false false (PVar "names") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "pieces")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EVar "text") (EBlock (DoLet false false (PVar "spelled") (EApp (EApp (EApp (EVar "spellings") (EApp (EApp (EVar "freshNamePrefix") (ELit (LInt 0))) (EVar "text"))) (ELit (LInt 0))) (EVar "names"))) (DoExpr (EBinOp "++" (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EVar "spellPiece") (EVar "spelled"))) (EVar "pieces"))) (EVar "rest"))))))))
(DTypeSig false "freshNamePrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshNamePrefix" ((PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (ELit (LString "__pt")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (EVar "n")) (ELit (LString "x"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (EVar "prefix")) (EVar "text")) (EApp (EApp (EVar "freshNamePrefix") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "text")) (EVar "prefix")))))
(DTypeSig false "spellings" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "spellings" (PWild PWild (PList)) (EListLit))
(DFunDef false "spellings" ((PVar "prefix") (PVar "i") (PCons (PVar "g") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "g") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "spellings") (EVar "prefix")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "spellPiece" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "spellPiece" ((PVar "spelled") (PTuple (PVar "before") (PVar "g"))) (EBinOp "++" (EVar "before") (EApp (EApp (EVar "optionOr") (EVar "g")) (EApp (EApp (EVar "lookupAssoc") (EVar "g")) (EVar "spelled")))))
(DTypeSig false "generatedPieces" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "generatedPieces" ((PVar "text")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "text")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "at" (clause ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (lgb "finish" (clause ((PVar "from") (PVar "pieces")) (ETuple (EApp (EVar "reverseL") (EVar "pieces")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "n")) (EVar "text"))))) (lgb "scanCode" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "codeAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "named"))))) (lgb "codeAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "$"))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "identEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "j")) (EVar "j")) (EVar "stack")) (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "i")) (EVar "text")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EVar "j")) (EVar "text"))) (EVar "pieces"))) (EVar "True")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "not") (EVar "named"))) (EMatch (EApp (EApp (EVar "readCharacter") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "not") (EVar "named"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "'")))) (EMatch (EApp (EApp (EVar "readByteLiteral") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "True")))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EApp (EVar "openBrace") (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "}"))) (EMatch (EVar "stack") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCons (PLit (LInt 1)) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "outer")) (EVar "pieces"))) (arm (PCons (PVar "d") (PVar "outer")) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "::" (EBinOp "-" (EVar "d") (ELit (LInt 1))) (EVar "outer"))) (EVar "pieces")) (EVar "False")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "isIdentChar") (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (lgb "scanStr" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EVar "strAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces"))))) (lgb "strAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "{")))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EBinOp "::" (ELit (LInt 1)) (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "identEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "||" (EApp (EVar "isIdentChar") (EApp (EVar "at") (EVar "j"))) (EBinOp "==" (EApp (EVar "at") (EVar "j")) (ELit (LChar "$"))))) (EApp (EVar "identEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j"))))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "False"))))
(DTypeSig false "openBrace" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openBrace" ((PList)) (EListLit))
(DFunDef false "openBrace" ((PCons (PVar "d") (PVar "outer"))) (EBinOp "::" (EBinOp "+" (EVar "d") (ELit (LInt 1))) (EVar "outer")))
(DTypeSig true "declToString" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declToString" ((PVar "d")) (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))))
(DTypeSig true "programToString" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "programToString" ((PVar "decls")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "declLine")) (EVar "decls"))))
(DTypeSig false "declLine" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declLine" ((PVar "d")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))) (ELit (LString "\n"))))
(DTypeSig false "effAxesDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Doc")))
(DFunDef false "effAxesDoc" ((PList)) (EVar "Nil"))
(DFunDef false "effAxesDoc" ((PVar "axes")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "a")))) (ELit (LString ""))))) (EVar "axes"))))) (EApp (EVar "text") (ELit (LString ")"))))))
