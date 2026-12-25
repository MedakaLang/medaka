# META
source_lines=1077
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted comment-preserving formatter — `formatParsed`, the driver over
-- compiler/tools/printer.mdk's comment-free Doc printer.
--
-- Walks the top-level declarations in source order, interleaving the lexer's
-- captured comment side-channel (compiler/frontend/lexer.mdk `collectComments`
-- → `Comment line col text`) using the parser's position side-channel
-- (compiler/frontend/parser.mdk `parseWithPositions` → `Positions`: per-decl
-- `(line, end_line)`, flat `data`-variant start lines).
--
-- Comment placement, per declaration:
--   * leading comments (`c_line < decl.line`) flush as standalone lines, with
--     a blank-line gap when `target_line - cursor >= 2`;
--   * a single-line comment on `decl.end_line` is a TRAILING comment rendered
--     inline after the decl (`"  " ++ text`);
--   * a `DData` decl consumes its variants' source lines so an interior
--     comment anchors before the variant it precedes
--     (`printDataDeclCommented`) or, for a single-variant record, before the
--     field it precedes (`printNamedFieldData`);
--   * every other interior comment is handed to the printer
--     (`setComments`), which attaches it to the layout unit it documents —
--     the statement, arm, element, argument, operand or method — so it rides
--     along with that unit through any reflow;
--   * a comment the printer could not place makes the whole declaration fall
--     back to its ORIGINAL source text (the verbatim safety net), and so
--     does one whose comments, once printed, stand beside other code than
--     before (`tools/fmt_faithful.mdk`), so no comment is ever moved across a
--     boundary or dropped;
--   * every comment is accounted for at the end (`checkCommentCount`): a
--     formatter run that would lose one refuses to produce output;
--   * the output is parsed, and when it is not the program that was read, each
--     declaration that does not read back as itself keeps its source text.
--
-- Pure state threading (no refs): the cursor quartet (cs / vlines / cursor /
-- started) plus the output pieces is carried as an explicit `FmtState` and the
-- output pieces are accumulated reversed, then concatenated once at the end.

import frontend.ast.{
  DataVis(..), Variant(..), ConPayload(..), Decl(..), Loc(..), bareDecl,
  declNameLoc
}
import tools.printer.{
  render,
  printDecl,
  printDataDeclCommented,
  printNamedFieldData,
  PComment(..),
  setComments,
  takeLeftoverComments,
  commentsPlaced,
  setTrailingCommas,
  setImportForced,
  setUnitStarts,
}
import frontend.lexer.{
  Token(..),
  Comment,
  commentLine,
  commentCol,
  commentText,
  collectComments,
  tokenizeWithOffsetPairs,
}
import frontend.parser.{
  parseSourceSyntaxPairs,
  parseResultPairs,
  prescanErrorPairs,
  ParseError(..),
  DeclPos,
  positionsDecls,
  positionsVariantLines,
  declPosLine,
  declPosEndLine,
}
import frontend.parse_result.{
  ParsedSource, parsedDecls, parsedPositions, parsedMetadata,
  metadataTrailingCommas, metadataUnitStarts, parseErrorMessage
}
import tools.fmt_faithful.{commentsKept, sameDecl, sameProgram}
import support.char.{hiddenInSource}
import list.{head, last, zip, zipWith}
import string.{trimLeft}
import support.util.{
  anyList,
  listLen,
  reverseL,
  isEmptyL,
  isNonEmptyL,
  filterList,
  splitNl,
  joinNl,
}

-- ── `medaka fmt`'s three output modes ─────────────
-- Rewrite the file, print the formatted text, or only report that it differs.
-- Only `FmtWrite` mutates; the other two are read-only, which is why the
-- default is `FmtCheck`.  The flags that select one are parsed by the verb in
-- `compiler/driver/medaka_cli.mdk`.
public export data FmtMode = FmtWrite | FmtStdout | FmtCheck

-- ── State ─────────────────────────────────────────
-- pieces : output fragments, REVERSED (cons-prepend, reverse+concat at end)
-- cs     : remaining captured comments, source order
-- vlines : remaining `data`-variant start lines, decl order
-- cursor : last consumed source line
-- started: whether any output has been emitted (gates the blank-line rule)
-- placed : comments emitted so far (for the final accounting)
data FmtState = FmtState (List String) (List Comment) (List Int) Int Bool Int

fmtPieces : FmtState -> List String
fmtPieces (FmtState pieces _ _ _ _ _) = pieces

-- What a walk reads: the source lines, the trailing commas the parser recorded,
-- and whether each printed declaration is parsed and compared with its own.
data FmtInput = FmtInput {
  srcLines : Array String,
  commas : List (Int, Int),
  readBack : Bool,
}

-- A declaration to print, and the one it was read as when a codemod changed it.
data Subject = Subject Decl (Option Decl)

-- ── String helpers ────────────────────────────────

-- Count '\n' in a comment lexeme — a multi-line block comment advances the
-- cursor by that many lines.
countNl : String -> Int
countNl s = countNlChars (stringToChars s) 0 (arrayLength (stringToChars s)) 0

countNlChars : Array Char -> Int -> Int -> Int -> Int
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
countNlChars src i n acc
  | i >= n = acc
  | charAt src i == '\n' = countNlChars src (i + 1) n (acc + 1)
  | otherwise = countNlChars src (i + 1) n acc

charAt : Array Char -> Int -> Char
charAt src i = arrayGetUnsafe i src

-- True iff the lexeme is single-line (no embedded '\n'); a trailing comment
-- must be single-line.
isSingleLine : String -> Bool
isSingleLine s = countNl s == 0

-- ── Blank-line / comment emission ─────────────────

-- Prepend a blank line when started and the gap to `targetLine` is >= 2.
blankLineIfNeeded : List String -> Int -> Int -> Bool -> List String
blankLineIfNeeded pieces targetLine cursor started =
  if started && targetLine - cursor >= 2 then "\n" :: pieces else pieces

-- Emit one standalone comment: blank-line gate, then the lexeme + newline;
-- advance cursor past any embedded newlines; mark started.
emitComment : FmtState -> Comment -> FmtState
emitComment (FmtState pieces cs vlines cursor started placed) c =
  let pieces1 = blankLineIfNeeded pieces (commentLine c) cursor started
  let pieces2 = "\n" :: commentText c :: pieces1
  let nls = countNl (commentText c)
  FmtState pieces2 cs vlines (commentLine c + nls) True (placed + 1)

-- Emit all pending comments strictly above `line`.
flushBefore : FmtState -> Int -> FmtState
flushBefore (FmtState pieces [] vlines cursor started placed) _ =
  FmtState pieces [] vlines cursor started placed
flushBefore (FmtState pieces (c :: rest) vlines cursor started placed) line =
  if commentLine c < line then
    flushBefore
      (emitComment (FmtState pieces rest vlines cursor started placed) c)
      line
  else
    FmtState pieces (c :: rest) vlines cursor started placed

-- ── Variant-line + interior-comment bucketing (DData) ─────

-- Take the next k variant start lines off `vlines`.
takeNVariantLines : List Int -> Int -> (List Int, List Int)
takeNVariantLines vlines k = takeNVarGo vlines k []

takeNVarGo : List Int -> Int -> List Int -> (List Int, List Int)
takeNVarGo vlines k acc
  | k <= 0 = (vlines, reverseL acc)
  | otherwise = match vlines
    [] => (vlines, reverseL acc)
    x :: rest => takeNVarGo rest (k - 1) (x :: acc)

-- Pop (WITHOUT emitting) the pending comments strictly above `line`, returning
-- their lexemes in source order plus the leftover comment stream.
takeBefore : List Comment -> Int -> (List String, List Comment)
takeBefore cs line = takeBeforeGo cs line []

takeBeforeGo : List Comment -> Int -> List String -> (List String, List Comment)
takeBeforeGo [] _ acc = (reverseL acc, [])
takeBeforeGo (c :: rest) line acc =
  if commentLine c < line then
    takeBeforeGo rest line (commentText c :: acc)
  else
    (reverseL acc, c :: rest)

-- Pop a variant's TRAILING comments: the single-line comments on `line`, where
-- it starts, and those that end one of its later lines, up to the line `next`
-- where the next variant starts.
takeVariantTrailing : Array String ->
  List Comment ->
  Int ->
  Option Int ->
  (List String, List Comment)
takeVariantTrailing srcLines cs0 line next = go cs0
  where
    go (c :: rest)
      | endsVariant c =
        let (more, leftover) = go rest
        (commentText c :: more, leftover)
    go cs = ([], cs)
    endsVariant c =
      isSingleLine (commentText c)
        && (commentLine c == line
          || not (isStandaloneSrc srcLines c)
            && optionOr True (map (> commentLine c) next))

-- For each variant line, pop its preceding (leading) comments AND its trailing
-- comments.  Returns per-variant (leading, trailing) lexeme lists (parallel to
-- vls) and the leftover stream.
vcommentsFor : Array String ->
  List Comment ->
  List Int ->
  (List (List String, List String), List Comment)
vcommentsFor _ cs [] = ([], cs)
vcommentsFor srcLines cs (l :: ls) = match takeBefore cs l
  (leading, rest1) => match takeVariantTrailing srcLines rest1 l (head ls)
    (trailing, rest2) => match vcommentsFor srcLines rest2 ls
      (more, leftover) => ((leading, trailing) :: more, leftover)

allEmptyPairs : List (List String, List String) -> Bool
allEmptyPairs [] = True
allEmptyPairs ((ld, tr) :: xs) = isEmptyL ld && isEmptyL tr && allEmptyPairs xs

countPairs : List (List String, List String) -> Int
countPairs [] = 0
countPairs ((ld, tr) :: xs) = listLen ld + listLen tr + countPairs xs

-- ── Per-declaration rendering ─────────────────────

-- Render one declaration's Doc, consuming variant lines for a DData (always,
-- to keep vlines aligned) and interleaving any interior comment before the
-- variant it documents.  Other decls render opaquely.
declDoc : FmtState -> Array String -> Decl -> (String, FmtState)
declDoc (FmtState pieces cs vlines cursor started placed) srcLines (d@(DData { dataVis = vis, dataName = n, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataCtorBinders = binders, dataDerives = derives })) =
  match takeNVariantLines vlines (listLen variants)
    (vlinesRest, vls) => match vcommentsFor srcLines cs vls
      (vcomments, csRest) =>
        if listLen vcomments == listLen variants
          && not (allEmptyPairs vcomments) then
          (
            render
              (printDataDeclCommented
                vis
                n
                params
                kinds
                variants
                binders
                derives
                vcomments),
            FmtState
              pieces
              csRest
              vlinesRest
              cursor
              started
              (placed + countPairs vcomments),
          )
        else
          (
            render (printDecl d),
            FmtState pieces cs vlinesRest cursor started placed,
          )
declDoc st _ decl = (render (printDecl decl), st)

-- ── Trailing comments ─────────────────────────────

-- A comment on the decl's final source line, single-line, is trailing: pull it
-- out of the pending stream so it renders inline.  Order-preserving partition.
isTrailing : Int -> Comment -> Bool
isTrailing endLine c = commentLine c == endLine && isSingleLine (commentText c)

takeTrailing : List Comment -> Int -> (List Comment, List Comment)
takeTrailing cs endLine = (
  filterList (isTrailing endLine) cs,
  filterList (c => not (isTrailing endLine c)) cs,
)

-- Append the inline trailing comments after the decl text.
appendTrailing : List String -> List Comment -> List String
appendTrailing pieces [] = pieces
appendTrailing pieces (c :: cs) =
  appendTrailing (commentText c :: "  " :: pieces) cs

-- ── Interior comments ─────────────────────────────

-- A comment strictly inside a multi-line decl's span (line < c.line <
-- end_line), or on the decl's own first line after its header.
isInterior : Int -> Int -> Comment -> Bool
isInterior startLine endLine c =
  let l = commentLine c
  l >= startLine && l < endLine
    || l == endLine && not (isSingleLine (commentText c))

isDataDeclF : Decl -> Bool
isDataDeclF (DData { dataOrigin = _ }) = True
isDataDeclF (DAttrib _ inner) = isDataDeclF inner
isDataDeclF _ = False

isImportDecl : Decl -> Bool
isImportDecl (DUse _ _ _) = True
isImportDecl _ = False

-- A single-variant record-style data decl (`data X = X { f : T, ... }`).  Its
-- per-field trailing comments cannot be carried by the per-VARIANT vcommentsFor
-- machinery (one variant, many field comments) — such a decl renders
-- one-field-per-line (printNamedFieldData) and the comments are spliced in by
-- source-line index.
isSingleNamedFieldData : Decl -> Bool
isSingleNamedFieldData (DData { dataCtors = [Variant _ (ConNamed _ _)] }) = True
isSingleNamedFieldData _ = False

-- Render a single-variant named-field data decl one-field-per-line, consuming
-- its one variant line (to keep vlines aligned).  `derivesOwnLine` puts the
-- deriving clause below the closing brace (`commentAfterFields`).
renderNamedFieldMulti : FmtState -> Decl -> Bool -> (String, FmtState)
renderNamedFieldMulti (FmtState pieces cs vlines cursor started placed) (DData { dataVis = vis, dataName = n, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataCtorBinders = binders, dataDerives = derives }) derivesOwnLine =
  match takeNVariantLines vlines 1
    (vlinesRest, _) => (
      render
        (printNamedFieldData
          vis
          n
          params
          kinds
          variants
          binders
          derives
          derivesOwnLine),
      FmtState pieces cs vlinesRest cursor started placed,
    )
renderNamedFieldMulti st decl _ = declDoc st (arrayFromList []) decl

-- Does an interior comment come after the last field, on the closing brace's
-- line or between it and `deriving`?  The splice (`classifyIdxs`) puts the
-- header on output line 0 and field i on line i + 1, so the brace is line
-- `nFields + 1`.  Such a comment needs `deriving` on a line of its own: on the
-- brace's line, a standalone comment would have no output line left to precede
-- and a trailing one would become the decl's trailing comment, and either way
-- the next run would no longer see an interior comment and would print the
-- record on one line.
commentAfterFields : Array String -> Int -> Decl -> List Comment -> Bool
commentAfterFields srcLines headerLine decl interior =
  let nFields = namedFieldCount decl
  isNonEmptyL
    (filterList
      (t => classifiedIdx t > nFields)
      (classifyIdxs headerLine srcLines 0 interior))

classifiedIdx : (Comment, Int, CKind) -> Int
classifiedIdx (_, idx, _) = idx

namedFieldCount : Decl -> Int
namedFieldCount (DData { dataCtors = [Variant _ (ConNamed fields _)] }) =
  listLen fields
namedFieldCount _ = 0

-- Splice interior comments into a rendered record decl by output-line index
-- (header on line 0, field i on line i+1): a STANDALONE comment renders as its
-- own line above the field it precedes; a TRAILING comment is appended to its
-- field's line.  Returns (newDeclStr, consumedComments).
spliceInterior : Array String ->
  String ->
  Int ->
  List Comment ->
  (String, List Comment)
spliceInterior srcLines declStr startLine interior =
  let outLines = splitNl declStr
  let classified = classifyIdxs startLine srcLines 0 interior
  let groups = groupRuns classified
  match attachInterior outLines groups 0
    (newLines, consumed) => (joinNl newLines, consumed)

-- Fetch source line `n` (1-indexed) from the whole-file `srcLines`, or "".
-- `n <= 1` reads the first line; O(1) because `srcLines` is an Array built
-- once per `formatParsed` call.
nthLine : Array String -> Int -> String
nthLine srcLines n =
  let i = if n <= 1 then 0 else n - 1
  if i < arrayLength srcLines then arrayGetUnsafe i srcLines else ""

-- A comment is STANDALONE iff nothing but whitespace precedes it on its own
-- SOURCE line — its column equals that line's own leading-space count.
isStandaloneSrc : Array String -> Comment -> Bool
isStandaloneSrc srcLines c =
  commentCol c == leadingSpaceCount (nthLine srcLines (commentLine c))

data CKind = CTrailing | CStandalone

classifyKind : Array String -> Comment -> CKind
classifyKind srcLines c =
  if isStandaloneSrc srcLines c then CStandalone else CTrailing

-- Map each interior comment to its OUTPUT-line index and its kind, accounting
-- for the source lines already eaten by earlier STANDALONE comments.
classifyIdxs : Int ->
  Array String ->
  Int ->
  List Comment ->
  List (Comment, Int, CKind)
classifyIdxs startLine srcLines eaten0 xs0 = go eaten0 xs0
  where
    go _ [] = []
    go eaten (c :: cs) =
      let k = classifyKind srcLines c
      let idx = commentLine c - startLine - eaten
      let eaten1 = match k
        CStandalone => eaten + 1
        CTrailing => eaten
      (c, idx, k) :: go eaten1 cs

-- Group consecutive (source-order) comments sharing the same computed index.
groupRuns : List (Comment, Int, CKind) -> List (Int, List (Comment, CKind))
groupRuns [] = []
groupRuns ((c, i, k) :: rest) = match spanSameIdx i rest
  (same, rest2) => (i, (c, k) :: map dropIdx same) :: groupRuns rest2

dropIdx : (Comment, Int, CKind) -> (Comment, CKind)
dropIdx (c, _, k) = (c, k)

spanSameIdx : Int ->
  List (Comment, Int, CKind) ->
  (List (Comment, Int, CKind), List (Comment, Int, CKind))
spanSameIdx _ [] = ([], [])
spanSameIdx i ((c, j, k) :: rest) =
  if i == j then match spanSameIdx i rest
    (same, rest2) => ((c, j, k) :: same, rest2)
  else
    ([], (c, j, k) :: rest)

attachInterior : List String ->
  List (Int, List (Comment, CKind)) ->
  Int ->
  (List String, List Comment)
attachInterior [] _ _ = ([], [])
attachInterior (ln :: rest) groups idx = match takeGroupFor idx groups
  (mine, groupsRest) => match attachInterior rest groupsRest (idx + 1)
    (restLines, consumed1) => match mine
      [] => (ln :: restLines, consumed1)

      _ =>
        let standalone = filterList (p => isStandaloneP p) mine
        let trailing = filterList (p => not (isStandaloneP p)) mine
        let ln1 = appendTrailingP ln trailing
        let above = standaloneLinesFor ln (map fst standalone)
        (above ++ (ln1 :: restLines), map fst mine ++ consumed1)

isStandaloneP : (Comment, CKind) -> Bool
isStandaloneP (_, CStandalone) = True
isStandaloneP (_, CTrailing) = False

appendTrailingP : String -> List (Comment, CKind) -> String
appendTrailingP ln [] = ln
appendTrailingP ln ((c, _) :: rest) =
  appendTrailingP "\{ln}  \{commentText c}" rest

takeGroupFor : Int ->
  List (Int, List (Comment, CKind)) ->
  (List (Comment, CKind), List (Int, List (Comment, CKind)))
takeGroupFor _ [] = ([], [])
takeGroupFor idx ((i, cs) :: rest) =
  if i == idx then (cs, rest) else ([], (i, cs) :: rest)

-- Render each comment in `cs` as its own line, indented to match `ln`'s own
-- leading whitespace, or to the fields' when `ln` closes them.
standaloneLinesFor : String -> List Comment -> List String
standaloneLinesFor ln cs =
  let ind = leadingSpaces ln
  let inside = if stringSlice 0 1 (trimLeft ln) == "}" then "  " else ""
  map (c => ind ++ inside ++ commentText c) cs

leadingSpaceCount : String -> Int
leadingSpaceCount s = leadingSpaceCountGo (stringToChars s) 0 (stringLength s)

leadingSpaceCountGo : Array Char -> Int -> Int -> Int
leadingSpaceCountGo src i0 n = go i0
  where
    go i
      | i >= n = i
      | charAt src i == ' ' = go (i + 1)
      | otherwise = i

-- The leading run is spaces by definition, so it is a prefix slice of `s`.
leadingSpaces : String -> String
leadingSpaces s = stringSlice 0 (leadingSpaceCount s) s

-- Drop the consumed comments from the pending stream (order-preserving), by
-- source line — interior comment lines are unique per output line.
dropConsumed : List Comment -> List Comment -> List Comment
dropConsumed cs consumed =
  filterList (c => not (anyLineEq (commentLine c) consumed)) cs

anyLineEq : Int -> List Comment -> Bool
anyLineEq _ [] = False
anyLineEq l (c :: cs) = if commentLine c == l then True else anyLineEq l cs

-- ── Verbatim safety-net ───────────────────────────
-- A declaration with an interior comment the printer could not attach keeps
-- its ORIGINAL source lines: no comment is ever moved or dropped.

-- Extract source lines [startLine .. endLine] (1-based, inclusive) and rejoin
-- them exactly.
verbatimSpan : Array String -> Int -> Int -> String
verbatimSpan srcLines startLine endLine =
  joinNl (spanLines srcLines startLine endLine)

-- Source lines [startLine .. endLine] (1-based, inclusive, clamped to the
-- file), built from the end so the result is a plain cons chain.
spanLines : Array String -> Int -> Int -> List String
spanLines srcLines startLine endLine =
  spanGo srcLines (min (arrayLength srcLines) endLine) (max 1 startLine) []

spanGo : Array String -> Int -> Int -> List String -> List String
spanGo srcLines idx0 lo acc0 = go idx0 acc0
  where
    go idx acc
      | idx < lo = acc
      | otherwise = go (idx - 1) (arrayGetUnsafe (idx - 1) srcLines :: acc)

-- ── Main walk ─────────────────────────────────────

-- Split the (source-line-sorted) comment stream into those on this decl's
-- lines, up to `endLine`, and those after them.  A comment that starts on the
-- line where one of the decl's comments ends is the decl's too.  The perf seam:
-- every per-decl scan below is bounded by this decl's own comments.
splitByEndLine : List Comment -> Int -> (List Comment, List Comment)
splitByEndLine [] _ = ([], [])
splitByEndLine (c :: rest) endLine =
  if commentLine c > endLine then
    ([], c :: rest)
  else match splitByEndLine rest (max endLine (commentEndLine c))
    (mine, after) => (c :: mine, after)

commentEndLine : Comment -> Int
commentEndLine c = commentLine c + countNl (commentText c)

appendAfterComments : FmtState -> List Comment -> FmtState
appendAfterComments (FmtState p c v cur s pl) after =
  FmtState p (c ++ after) v cur s pl

-- The printer's view of a comment: line, column, lexeme, standalone flag.
toPComment : Array String -> Comment -> PComment
toPComment srcLines c =
  PComment
    (commentLine c)
    (commentCol c)
    (commentText c)
    (isStandaloneSrc srcLines c)

-- A trailing comma the parser recorded, by its closing bracket, on one of the
-- decl's lines (an import member list's pin).
anyCommaWithin : Int -> Int -> List (Int, Int) -> Bool
anyCommaWithin lo hi xs0 = go xs0
  where
    go [] = False
    go ((l, _) :: rest) = l >= lo && l <= hi || go rest

-- Process one (decl, declPos) pair.  Narrows the pending comment stream to
-- this decl's span before dispatching; the after-span remainder is
-- re-appended on the way out.
stepDecl : FmtState -> FmtInput -> Subject -> DeclPos -> FmtState
stepDecl st input subject dp =
  let line = declPosLine dp
  let endLine = declPosEndLine dp
  let st1 = flushBefore st line
  match st1
    FmtState pieces1 cs1 vlines1 cursor1 started1 placed1 =>
      match splitByEndLine cs1 endLine
        (mine, after) =>
          let stSpan = FmtState pieces1 mine vlines1 cursor1 started1 placed1
          let stOut = stepDeclSpan stSpan input subject line endLine
          appendAfterComments stOut after

-- The per-decl body, over a comment stream narrowed to [line, endLine].  A
-- declaration whose printed text does not keep its comments in place, or, when
-- asked, does not read back as the declaration, keeps its source text.  The
-- comments of a changed declaration are looked for in the text of the unchanged
-- one, whose tokens are the source's.
stepDeclSpan : FmtState -> FmtInput -> Subject -> Int -> Int -> FmtState
stepDeclSpan (FmtState pieces0 cs vlines cursor started placed) input (Subject decl changedFrom) line endLine =
  let pieces = blankLineIfNeeded pieces0 line cursor started
  let st = FmtState [] cs vlines cursor started placed
  let print d =
    if isDataDeclF d then
      stepAttributedData st input.srcLines d line endLine
    else
      stepExprDecl st input.srcLines input.commas d line endLine
  let (FmtState own csRest vlinesRest cursor2 started2 placed2) = print decl
  let commented = match changedFrom
    Some original if isNonEmptyL cs => fmtPieces (print original)
    _ => own
  let source = verbatimDecl input.srcLines pieces0 cursor line endLine cs
  let faithful =
    (isEmptyL cs || commentsKept source (printedText commented))
      && (not input.readBack || sameProgram [decl] (printedText own))
  if faithful then
    FmtState (own ++ pieces) csRest vlinesRest cursor2 started2 placed2
  else
    FmtState
      ("\n" :: source :: pieces)
      []
      vlinesRest
      (max endLine (lastCommentLine cs))
      True
      (placed + listLen cs)

printedText : List String -> String
printedText pieces = stringConcat (reverseL pieces)

lastCommentLine : List Comment -> Int
lastCommentLine cs = fold (l c => max l (commentEndLine c)) 0 cs

-- The source text of a declaration and of every comment on its lines.  A block
-- comment that ends on its first line has been emitted (it is the head of
-- [pieces], and [cursor] is its last line), so the text starts after it, at the
-- margin; one that starts on its last line ends the text.
verbatimDecl : Array String ->
  List String ->
  Int ->
  Int ->
  Int ->
  List Comment ->
  String
verbatimDecl srcLines pieces cursor line endLine cs =
  let whole = verbatimSpan srcLines line (max endLine (lastCommentLine cs))
  match pieces
    _ :: comment :: _ if cursor == line =>
      let shared = optionOr "" (last (splitNl comment))
      trimLeft (stringSlice (stringLength shared) (stringLength whole) whole)
    _ => whole

-- A non-data declaration: the printer places every interior comment; any it
-- cannot place sends the declaration to the verbatim safety net.
stepExprDecl : FmtState ->
  Array String ->
  List (Int, Int) ->
  Decl ->
  Int ->
  Int ->
  FmtState
stepExprDecl (FmtState pieces2 cs1 vlines1 _cursor1 _started1 placed1) srcLines commas decl line endLine =
  let interior = filterList (isInterior line endLine) cs1
  setComments (map (toPComment srcLines) interior) (endLine + 1)
  setImportForced (isImportDecl decl && anyCommaWithin line endLine commas)
  let declStr0 = render (printDecl decl)
  let leftover = takeLeftoverComments ()
  let placedNow = commentsPlaced ()
  if isNonEmptyL leftover then
    -- The verbatim span [line .. endLine] contains every comment on those
    -- lines; consume the decl's whole pending prefix.
    let inSpan = filterList (c => commentLine c <= endLine) cs1
    let csRest = filterList (c => commentLine c > endLine) cs1
    let pieces3 = "\n" :: verbatimSpan srcLines line endLine :: pieces2
    FmtState pieces3 csRest vlines1 endLine True (placed1 + listLen inSpan)
  else
    let cs3 = dropConsumed cs1 interior
    match takeTrailing cs3 endLine
      (trailing, csRest) =>
        let pieces4 = appendTrailing (declStr0 :: pieces2) trailing
        FmtState
          ("\n" :: pieces4)
          csRest
          vlines1
          endLine
          True
          (placed1 + placedNow + listLen trailing)

-- A `data` declaration under its attributes, if any: the attribute lines, then
-- the bare declaration from the line of its name.  A comment above that line has
-- no place in the printed form, so it sends the declaration to the verbatim
-- safety net.
stepAttributedData : FmtState -> Array String -> Decl -> Int -> Int -> FmtState
stepAttributedData st srcLines (d@(DData {})) line endLine =
  stepDataDecl st srcLines d line endLine
stepAttributedData (FmtState pieces cs vlines cursor started placed) srcLines decl line endLine =
  let bare = bareDecl decl
  let nameLine = match declNameLoc bare
    Some (Loc _ l _ _ _) => l
    None => line
  if anyList (c => commentLine c < nameLine) cs then
    let (vlinesRest, _) = takeNVariantLines vlines (variantCount bare)
    FmtState
      ("\n" :: verbatimSpan srcLines line endLine :: pieces)
      []
      vlinesRest
      endLine
      True
      (placed + listLen cs)
  else
    let whole = render (printDecl decl)
    let attrsLength =
      stringLength whole - stringLength (render (printDecl bare))
    let attrs = stringSlice 0 attrsLength whole
    stepDataDecl
      (FmtState (attrs :: pieces) cs vlines cursor started placed)
      srcLines
      bare
      nameLine
      endLine

variantCount : Decl -> Int
variantCount (DData { dataCtors }) = listLen dataCtors
variantCount _ = 0

-- A bare `data` declaration: interior comments are placed per variant
-- (`printDataDeclCommented`) or, for a single-variant record with field
-- comments, per field (`printNamedFieldData` + a line-index splice).
stepDataDecl : FmtState -> Array String -> Decl -> Int -> Int -> FmtState
stepDataDecl (FmtState pieces2 cs1 vlines1 cursor1 started1 placed1) srcLines decl line endLine =
  -- The variant's OWN source line (`| X {` of a two-line header, else the
  -- decl's start line).
  let variantLine = match vlines1
    vl :: _ => vl
    [] => line
  -- A comment on the variant's own line is a variant-TRAILING comment, not a
  -- field comment, so it must not route the decl onto the per-field path.
  let fieldComments =
    filterList
      (c => commentLine c /= variantLine)
      (filterList (isStrictInterior line endLine) cs1)
  let nfMulti = isSingleNamedFieldData decl && isNonEmptyL fieldComments
  -- `printNamedFieldData` renders the header as ONE output line; a two-line
  -- source header (`data X =` / `  | X { ...`) originates on the variant's
  -- line, so that is the splice's base line.
  let headerLine = if nfMulti then variantLine else line
  let strictInterior = filterList (isStrictInterior line endLine) cs1
  let derivesOwnLine =
    nfMulti && commentAfterFields srcLines headerLine decl strictInterior
  -- A decl-trailing comment is taken out BEFORE the variant bucketing, so a
  -- one-line `data` keeps its comment on its own line.
  match takeTrailing cs1 endLine
    (trailing, csNoTrail) =>
      let st2 = FmtState pieces2 csNoTrail vlines1 cursor1 started1 placed1
      let rendered =
        if nfMulti then
          renderNamedFieldMulti st2 decl derivesOwnLine
        else
          declDoc st2 srcLines decl
      match rendered
        (declStr0, FmtState pieces3 cs3 vlines3 _cursor3 _started3 placed3) =>
          let interior =
            if nfMulti then
              filterList (isStrictInterior line endLine) cs3
            else
              []
          match spliceInterior srcLines declStr0 headerLine interior
            (declStr, consumed) =>
              let cs3b = dropConsumed cs3 consumed
              let pieces4 = appendTrailing (declStr :: pieces3) trailing
              FmtState
                ("\n" :: pieces4)
                cs3b
                vlines3
                endLine
                True
                (placed3 + listLen consumed + listLen trailing)

isStrictInterior : Int -> Int -> Comment -> Bool
isStrictInterior startLine endLine c =
  let l = commentLine c
  l > startLine && l < endLine && isSingleLine (commentText c)

walkDecls : FmtState -> FmtInput -> List Subject -> List DeclPos -> FmtState
walkDecls st0 input xs0 xs1 = go st0 xs0 xs1
  where
    go st [] _ = st
    go st _ [] = st
    go st (d :: ds) (p :: ps) = go (stepDecl st input d p) ds ps

-- ── Public entry ──────────────────────────────────

-- Print the declarations over the layout and the comments [parsed] was read with, each
-- literal spelled as [src] spells it.  Refuses (panics) rather than produce output that
-- lost a comment.
formatSubjects : Bool -> List Subject -> ParsedSource -> String -> String
formatSubjects readBack subjects parsed src =
  let positions = parsedPositions parsed
  let commas = metadataTrailingCommas (parsedMetadata parsed)
  let comments = collectComments src
  if listLen (positionsDecls positions) /= listLen subjects then
    panic
      "medaka fmt: internal error — declaration positions do not line up with the declarations; refusing to format"
  else
    setTrailingCommas commas
    setUnitStarts (metadataUnitStarts (parsedMetadata parsed))
    let st0 = FmtState [] comments (positionsVariantLines positions) 0 False 0
    let input = FmtInput {
      srcLines = arrayFromList (splitNl src),
      commas = commas,
      readBack = readBack,
    }
    let walked = walkDecls st0 input subjects (positionsDecls positions)
    let (FmtState pieces _ _ _ _ placed) = drainAll walked
    checkCommentCount (listLen comments) placed
    restoreVerbatimLiterals src (printedText pieces)

-- Every captured comment must have been emitted exactly once.
checkCommentCount : Int -> Int -> Unit
checkCommentCount total placed =
  if total /= placed then
    panic
      "medaka fmt: internal error — \{intToString total} comments in, \{intToString placed} placed; refusing to write output that would lose a comment"

-- Drain every remaining comment.
drainAll : FmtState -> FmtState
drainAll (FmtState pieces [] vlines cursor started placed) =
  FmtState pieces [] vlines cursor started placed
drainAll (FmtState pieces (c :: rest) vlines cursor started placed) =
  drainAll (emitComment (FmtState pieces rest vlines cursor started placed) c)

-- Convenience: parse + collect comments + format, from source text.
export
formatSource : String -> String
formatSource src = match tokenizeWithOffsetPairs src
  (toks, pairs) => formatSourcePairs src toks pairs

-- `formatSource` over an ALREADY-tokenized stream (`tokenizeWithOffsetPairs
-- src`), so a caller that lexed the source for its own parse does not lex it
-- again. Panics on a parse failure, as `parseWithPositions` does.
export
formatSourcePairs : String -> List Token -> List (Int, Int) -> String
formatSourcePairs src toks pairs = match parseSourceSyntaxPairs src toks pairs
  Some parsed => formatParsed src parsed
  None => panic "parse error"

-- Format using the immutable positions and cues from this source parse, to a text
-- that formatting leaves alone: a literal that a pass breaks over lines gains a
-- trailing comma, which the next pass reads as a forced break and may lay the text
-- around it out by.
export
formatParsed : String -> ParsedSource -> String
formatParsed src0 parsed0 = go passLimit src0 parsed0
  where
    go n src parsed =
      let formatted = formatOnce src parsed
      if n == 1 || formatted == src then
        formatted
      else
        let (toks, pairs) = tokenizeWithOffsetPairs formatted
        optionOr
          formatted
          (map
            (again => go (n - 1) formatted again)
            (parseSourceSyntaxPairs formatted toks pairs))

-- Most passes a run makes, the one that finds nothing to change included.
passLimit : Int
passLimit = 4

formatOnce : String -> ParsedSource -> String
formatOnce src parsed =
  let decls = parsedDecls parsed
  let subjects = map (d => Subject d None) decls
  let formatted = formatSubjects False subjects parsed src
  if sameProgram decls formatted then
    formatted
  else
    let checked = formatSubjects True subjects parsed src
    if sameProgram decls checked then
      checked
    else
      panic
        "medaka fmt: internal error — the formatted text is not the program that was read; refusing to produce it"

-- Print [parsed] with declarations changed by a codemod: [rewritten] is what each one
-- became, one for one.  A declaration with a comment the printer cannot place has only
-- its source text, which holds no change, so the result is then the line of the first
-- such declaration.
export
formatRewritten : String ->
  ParsedSource ->
  List (Decl, Bool) ->
  Result Int String
formatRewritten src parsed rewritten =
  let subject original (now, changed) =
    Subject now (if changed then Some original else None)
  let subjects = zipWith subject (parsedDecls parsed) rewritten
  let formatted = formatSubjects True subjects parsed src
  let now = map fst rewritten
  if sameProgram now formatted then
    Ok formatted
  else
    let lines = map declPosLine (positionsDecls (parsedPositions parsed))
    Err (firstChanged now formatted lines)

-- The line, among those of the declarations [decls], of the first one [text] reads
-- differently.
firstChanged : List Decl -> String -> List Int -> Int
firstChanged decls text lines =
  let (toks, pairs) = tokenizeWithOffsetPairs text
  let again = resultOr [] (parseResultPairs text toks pairs)
  let same = zipWith (a b => sameDecl a b) decls again
  let first = optionOr 1 (head lines)
  optionOr first (map snd (find ((kept, _) => not kept) (zip same lines)))

-- `medaka fmt`'s parse check and formatter in one, over an ALREADY-tokenized
-- stream.  Same verdict as `parseResultPairs` followed by `formatSourcePairs`,
-- without running the grammar twice: the pre-scans run first (they are not
-- redundant with the grammar; they reject some sources the grammar accepts,
-- e.g. `record P : Int`), then the formatting parse, which the grammar accepts
-- exactly when `parseResultWith` does.  Only when that parse fails does the
-- full `parseResultPairs` run, to produce the diagnostic it always produced.
export
formatSourceChecked : String ->
  List Token ->
  List (Int, Int) ->
  Result ParseError String
formatSourceChecked src toks pairs = match prescanErrorPairs src toks pairs
  Some e => Err e
  None => match parseSourceSyntaxPairs src toks pairs
    Some parsed => Ok (formatParsed src parsed)
    None =>
      map
        (_ => formatSourcePairs src toks pairs)
        (parseResultPairs src toks pairs)

-- What the parser says of [formatted], when it does not parse.  `medaka fmt
-- --write` asks this of the text it is about to put in a file's place: text
-- the parser refuses is a fault of the formatter, and the file is worth more
-- than the rewrite.
export
formattedParseFault : String -> Option String
formattedParseFault formatted = match tokenizeWithOffsetPairs formatted
  (toks, pairs) => match parseResultPairs formatted toks pairs
    Err e => Some (parseErrorMessage e)
    Ok _ => None

-- ── Verbatim-spelled literal preservation ─────────────
-- `formatParsed` re-renders every string literal in the canonical
-- double-quoted spelling (`printLit`, tools/printer.mdk) — the AST's `Lit`
-- type has no room to remember that a literal was written `"""..."""`.  This
-- restores the original spelling as a pure TEXT patch applied AFTER
-- formatting: a literal's span starts at its opening quote (at the `r` for a raw
-- literal), so a literal whose source starts `"""` or `r"` is spelled
-- verbatim.  Formatting never adds, removes, or
-- reorders string literals, so the Nth literal in the original source is the
-- Nth in the formatted output; the correlation is by ORDER alone.  Interpolated
-- literals are restored too (see stringLitSpans).

isTripleStringAt : String -> Int -> Bool
isTripleStringAt src pos = stringSlice pos (pos + 3) src == "\"\"\""

-- A raw literal's span starts at its `r`; no other literal does.
isRawStringAt : String -> Int -> Bool
isRawStringAt src pos =
  let opening = stringSlice pos (pos + 2) src
  opening == "r\"" || opening == "r#"

-- Each string and char literal in source order as (start, end).  A plain
-- literal is one `TString` or `TChar` token.  An interpolated literal is the
-- run from its `TInterpOpen`, whose span starts at the opening quote, to the
-- `TInterpEnd` that closes it, nested interpolations included, and is followed
-- by the literals inside its holes (outer before inner, so spans can nest).
stringLitSpans : List Token -> List (Int, Int) -> List (Int, Int)
stringLitSpans [] _ = []
stringLitSpans _ [] = []
stringLitSpans ((TString _) :: ts) ((s, e) :: ps) =
  (s, e) :: stringLitSpans ts ps
stringLitSpans ((TChar _) :: ts) ((s, e) :: ps) = (s, e) :: stringLitSpans ts ps
stringLitSpans ((TInterpOpen _) :: ts) ((s, _) :: ps) =
  match interpLitBody ts ps
    None => []
    Some (end, inner, ts2, ps2) => (s, end) :: inner ++ stringLitSpans ts2 ps2
stringLitSpans (_ :: ts) (_ :: ps) = stringLitSpans ts ps

-- The end of the interpolated literal whose opening was just consumed, the
-- literals inside its holes, and the tokens after it.
interpLitBody : List Token ->
  List (Int, Int) ->
  Option (Int, List (Int, Int), List Token, List (Int, Int))
interpLitBody [] _ = None
interpLitBody _ [] = None
interpLitBody ((TInterpEnd _) :: ts) ((_, e) :: ps) = Some (e, [], ts, ps)
interpLitBody ((TString _) :: ts) ((s, e) :: ps) =
  map
    ((end, inner, ts2, ps2) => (end, (s, e) :: inner, ts2, ps2))
    (interpLitBody ts ps)
interpLitBody ((TChar _) :: ts) ((s, e) :: ps) =
  map
    ((end, inner, ts2, ps2) => (end, (s, e) :: inner, ts2, ps2))
    (interpLitBody ts ps)
interpLitBody ((TInterpOpen _) :: ts) ((s, _) :: ps) = do
  (nend, nested, ts2, ps2) <- interpLitBody ts ps
  map
    ((end, inner, ts3, ps3) => (end, (s, nend) :: nested ++ inner, ts3, ps3))
    (interpLitBody ts2 ps2)
interpLitBody (_ :: ts) (_ :: ps) = interpLitBody ts ps

-- Whether each literal is kept as written, paired with its source text (empty
-- for any other literal, which is never restored).  A triple-quoted or raw
-- literal is kept, and so is a string or char literal that spells a character
-- as `\u{...}` and holds no character the printer escapes: the printer writes
-- a literal from its value, and a no-break space or a combining accent written
-- raw reads as a different string, or, alone between quotes, as nothing.
verbatimLitInfo : String -> List (Int, Int) -> List (Bool, String)
verbatimLitInfo _ [] = []
verbatimLitInfo src ((s, e) :: ls) =
  -- Bound: one slice per literal, at ascending offsets of the same source string.
  -- lint-disable-next-line rule-reslice-in-loop
  let text = stringSlice s e src
  let keep =
    isTripleStringAt src s
      || isRawStringAt src s
      || isSome (stringIndexOf "\\u{" text) && not (holdsHidden text)
  (keep, if keep then text else "") :: verbatimLitInfo src ls

-- A character the printer always escapes, written raw: such a literal is
-- left to the printer, which escapes it.
holdsHidden : String -> Bool
holdsHidden text = any (c => hiddenInSource (charCode c)) (stringToChars text)

-- Zip the original literal order against the formatted output's literal
-- spans, keeping only the ones that need restoring.  A token-count mismatch
-- is only safe at the TAIL (the final clause drops whatever is left).
tripleStringSubs : List (Bool, String) ->
  List (Int, Int) ->
  List (Int, Int, String)
tripleStringSubs ((True, raw) :: is) ((s, e) :: ss) =
  (s, e, raw) :: tripleStringSubs is ss
tripleStringSubs ((False, _) :: is) (_ :: ss) = tripleStringSubs is ss
tripleStringSubs _ _ = []

-- Apply substitutions to `out` in one pass.  `subs` is in ASCENDING offset
-- order.  A span inside an already-restored outer literal is skipped, so each
-- chunk is the untouched text between two spans.
applyTripleSubs : List (Int, Int, String) -> String -> String
applyTripleSubs subs out = stringConcat (applyTripleGo subs out 0 [])

-- Chunks are collected reversed and flipped once at the end.
applyTripleGo : List (Int, Int, String) ->
  String ->
  Int ->
  List String ->
  List String
applyTripleGo [] out cursor acc =
  reverseL (stringSlice cursor (stringLength out) out :: acc)
applyTripleGo ((s, e, raw) :: rest) out cursor acc =
  if s < cursor then
    applyTripleGo rest out cursor acc
  else
    -- Bound: one chunk per literal span, at ascending offsets of one output string.
    -- lint-disable-next-line rule-reslice-in-loop
    applyTripleGo rest out e (raw :: stringSlice cursor s out :: acc)

mayHaveRestorable : String -> Bool
mayHaveRestorable src =
  isSome (stringIndexOf "\"\"\"" src)
    || isSome (stringIndexOf "r\"" src)
    || isSome (stringIndexOf "r#" src)
    || isSome (stringIndexOf "\\u{" src)

-- A source with no `"""`, `r"`, `r#` or `\u{` substring has no literal to keep
-- as written, so there is nothing to restore and both tokenizations are
-- skipped.
restoreVerbatimLiterals : String -> String -> String
restoreVerbatimLiterals src formatted = match mayHaveRestorable src
  False => formatted
  True => match tokenizeWithOffsetPairs src
    (origToks, origSpans) => match tokenizeWithOffsetPairs formatted
      (fmtToks, fmtSpans) =>
        let origInfo = verbatimLitInfo src (stringLitSpans origToks origSpans)
        let fmtStrSpans = stringLitSpans fmtToks fmtSpans
        applyTripleSubs (tripleStringSubs origInfo fmtStrSpans) formatted
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Decl" true) (mem "Loc" true) (mem "bareDecl" false) (mem "declNameLoc" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "render" false) (mem "printDecl" false) (mem "printDataDeclCommented" false) (mem "printNamedFieldData" false) (mem "PComment" true) (mem "setComments" false) (mem "takeLeftoverComments" false) (mem "commentsPlaced" false) (mem "setTrailingCommas" false) (mem "setImportForced" false) (mem "setUnitStarts" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "Comment" false) (mem "commentLine" false) (mem "commentCol" false) (mem "commentText" false) (mem "collectComments" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseSourceSyntaxPairs" false) (mem "parseResultPairs" false) (mem "prescanErrorPairs" false) (mem "ParseError" true) (mem "DeclPos" false) (mem "positionsDecls" false) (mem "positionsVariantLines" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParsedSource" false) (mem "parsedDecls" false) (mem "parsedPositions" false) (mem "parsedMetadata" false) (mem "metadataTrailingCommas" false) (mem "metadataUnitStarts" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("tools" "fmt_faithful") ((mem "commentsKept" false) (mem "sameDecl" false) (mem "sameProgram" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenInSource" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false) (mem "zip" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "trimLeft" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false) (mem "reverseL" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "filterList" false) (mem "splitNl" false) (mem "joinNl" false))))
(DData Public "FmtMode" () ((variant "FmtWrite" (ConPos)) (variant "FmtStdout" (ConPos)) (variant "FmtCheck" (ConPos))) ())
(DData Private "FmtState" () ((variant "FmtState" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyCon "Bool") (TyCon "Int")))) ())
(DTypeSig false "fmtPieces" (TyFun (TyCon "FmtState") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fmtPieces" ((PCon "FmtState" (PVar "pieces") PWild PWild PWild PWild PWild)) (EVar "pieces"))
(DData Private "FmtInput" () ((variant "FmtInput" (ConNamed (field "srcLines" (TyApp (TyCon "Array") (TyCon "String"))) (field "commas" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "readBack" (TyCon "Bool"))))) ())
(DData Private "Subject" () ((variant "Subject" (ConPos (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Decl"))))) ())
(DTypeSig false "countNl" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "countNl" ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "countNlChars") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (EVar "s")))) (ELit (LInt 0))))
(DTypeSig false "countNlChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "countNlChars" ((PVar "src") (PVar "i") (PVar "n") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EApp (EVar "countNlChars") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "countNlChars") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "charAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "src") (PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src")))
(DTypeSig false "isSingleLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSingleLine" ((PVar "s")) (EBinOp "==" (EApp (EVar "countNl") (EVar "s")) (ELit (LInt 0))))
(DTypeSig false "blankLineIfNeeded" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "blankLineIfNeeded" ((PVar "pieces") (PVar "targetLine") (PVar "cursor") (PVar "started")) (EIf (EBinOp "&&" (EVar "started") (EBinOp ">=" (EBinOp "-" (EVar "targetLine") (EVar "cursor")) (ELit (LInt 2)))) (EBinOp "::" (ELit (LString "\n")) (EVar "pieces")) (EVar "pieces")))
(DTypeSig false "emitComment" (TyFun (TyCon "FmtState") (TyFun (TyCon "Comment") (TyCon "FmtState"))))
(DFunDef false "emitComment" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "c")) (EBlock (DoLet false false (PVar "pieces1") (EApp (EApp (EApp (EApp (EVar "blankLineIfNeeded") (EVar "pieces")) (EApp (EVar "commentLine") (EVar "c"))) (EVar "cursor")) (EVar "started"))) (DoLet false false (PVar "pieces2") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EVar "pieces1")))) (DoLet false false (PVar "nls") (EApp (EVar "countNl") (EApp (EVar "commentText") (EVar "c")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces2")) (EVar "cs")) (EVar "vlines")) (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EVar "nls"))) (EVar "True")) (EBinOp "+" (EVar "placed") (ELit (LInt 1)))))))
(DTypeSig false "flushBefore" (TyFun (TyCon "FmtState") (TyFun (TyCon "Int") (TyCon "FmtState"))))
(DFunDef false "flushBefore" ((PCon "FmtState" (PVar "pieces") (PList) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EListLit)) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed")))
(DFunDef false "flushBefore" ((PCon "FmtState" (PVar "pieces") (PCons (PVar "c") (PVar "rest")) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "line")) (EIf (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "line")) (EApp (EApp (EVar "flushBefore") (EApp (EApp (EVar "emitComment") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "rest")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (EVar "c"))) (EVar "line")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EBinOp "::" (EVar "c") (EVar "rest"))) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))))
(DTypeSig false "takeNVariantLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "takeNVariantLines" ((PVar "vlines") (PVar "k")) (EApp (EApp (EApp (EVar "takeNVarGo") (EVar "vlines")) (EVar "k")) (EListLit)))
(DTypeSig false "takeNVarGo" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "takeNVarGo" ((PVar "vlines") (PVar "k") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ETuple (EVar "vlines") (EApp (EVar "reverseL") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "vlines") (arm (PList) () (ETuple (EVar "vlines") (EApp (EVar "reverseL") (EVar "acc")))) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EApp (EApp (EVar "takeNVarGo") (EVar "rest")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takeBefore" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment"))))))
(DFunDef false "takeBefore" ((PVar "cs") (PVar "line")) (EApp (EApp (EApp (EVar "takeBeforeGo") (EVar "cs")) (EVar "line")) (EListLit)))
(DTypeSig false "takeBeforeGo" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment")))))))
(DFunDef false "takeBeforeGo" ((PList) PWild (PVar "acc")) (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EListLit)))
(DFunDef false "takeBeforeGo" ((PCons (PVar "c") (PVar "rest")) (PVar "line") (PVar "acc")) (EIf (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "line")) (EApp (EApp (EApp (EVar "takeBeforeGo") (EVar "rest")) (EVar "line")) (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EVar "acc"))) (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EBinOp "::" (EVar "c") (EVar "rest")))))
(DTypeSig false "takeVariantTrailing" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment"))))))))
(DFunDef false "takeVariantTrailing" ((PVar "srcLines") (PVar "cs0") (PVar "line") (PVar "next")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "endsVariant") (EVar "c")) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "leftover")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EVar "more")) (EVar "leftover")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "cs")) (ETuple (EListLit) (EVar "cs")))) (lgb "endsVariant" (clause ((PVar "c")) (EBinOp "&&" (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "line")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isStandaloneSrc") (EVar "srcLines")) (EVar "c"))) (EApp (EApp (EVar "optionOr") (EVar "True")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EApp (EVar "commentLine") (EVar "c"))))) (EVar "next"))))))))) (EApp (EVar "go") (EVar "cs0"))))
(DTypeSig false "vcommentsFor" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Comment")))))))
(DFunDef false "vcommentsFor" (PWild (PVar "cs") (PList)) (ETuple (EListLit) (EVar "cs")))
(DFunDef false "vcommentsFor" ((PVar "srcLines") (PVar "cs") (PCons (PVar "l") (PVar "ls"))) (EMatch (EApp (EApp (EVar "takeBefore") (EVar "cs")) (EVar "l")) (arm (PTuple (PVar "leading") (PVar "rest1")) () (EMatch (EApp (EApp (EApp (EApp (EVar "takeVariantTrailing") (EVar "srcLines")) (EVar "rest1")) (EVar "l")) (EApp (EVar "head") (EVar "ls"))) (arm (PTuple (PVar "trailing") (PVar "rest2")) () (EMatch (EApp (EApp (EApp (EVar "vcommentsFor") (EVar "srcLines")) (EVar "rest2")) (EVar "ls")) (arm (PTuple (PVar "more") (PVar "leftover")) () (ETuple (EBinOp "::" (ETuple (EVar "leading") (EVar "trailing")) (EVar "more")) (EVar "leftover")))))))))
(DTypeSig false "allEmptyPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool")))
(DFunDef false "allEmptyPairs" ((PList)) (EVar "True"))
(DFunDef false "allEmptyPairs" ((PCons (PTuple (PVar "ld") (PVar "tr")) (PVar "xs"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "ld")) (EApp (EVar "isEmptyL") (EVar "tr"))) (EApp (EVar "allEmptyPairs") (EVar "xs"))))
(DTypeSig false "countPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Int")))
(DFunDef false "countPairs" ((PList)) (ELit (LInt 0)))
(DFunDef false "countPairs" ((PCons (PTuple (PVar "ld") (PVar "tr")) (PVar "xs"))) (EBinOp "+" (EBinOp "+" (EApp (EVar "listLen") (EVar "ld")) (EApp (EVar "listLen") (EVar "tr"))) (EApp (EVar "countPairs") (EVar "xs"))))
(DTypeSig false "declDoc" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Decl") (TyTuple (TyCon "String") (TyCon "FmtState"))))))
(DFunDef false "declDoc" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "srcLines") (PAs "d" (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false))) (EMatch (EApp (EApp (EVar "takeNVariantLines") (EVar "vlines")) (EApp (EVar "listLen") (EVar "variants"))) (arm (PTuple (PVar "vlinesRest") (PVar "vls")) () (EMatch (EApp (EApp (EApp (EVar "vcommentsFor") (EVar "srcLines")) (EVar "cs")) (EVar "vls")) (arm (PTuple (PVar "vcomments") (PVar "csRest")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "vcomments")) (EApp (EVar "listLen") (EVar "variants"))) (EApp (EVar "not") (EApp (EVar "allEmptyPairs") (EVar "vcomments")))) (ETuple (EApp (EVar "render") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "printDataDeclCommented") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives")) (EVar "vcomments"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "csRest")) (EVar "vlinesRest")) (EVar "cursor")) (EVar "started")) (EBinOp "+" (EVar "placed") (EApp (EVar "countPairs") (EVar "vcomments"))))) (ETuple (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "cs")) (EVar "vlinesRest")) (EVar "cursor")) (EVar "started")) (EVar "placed")))))))))
(DFunDef false "declDoc" ((PVar "st") PWild (PVar "decl")) (ETuple (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "decl"))) (EVar "st")))
(DTypeSig false "isTrailing" (TyFun (TyCon "Int") (TyFun (TyCon "Comment") (TyCon "Bool"))))
(DFunDef false "isTrailing" ((PVar "endLine") (PVar "c")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")) (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "takeTrailing" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Comment"))))))
(DFunDef false "takeTrailing" ((PVar "cs") (PVar "endLine")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EVar "isTrailing") (EVar "endLine"))) (EVar "cs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isTrailing") (EVar "endLine")) (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "appendTrailing" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "appendTrailing" ((PVar "pieces") (PList)) (EVar "pieces"))
(DFunDef false "appendTrailing" ((PVar "pieces") (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EVar "appendTrailing") (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EBinOp "::" (ELit (LString "  ")) (EVar "pieces")))) (EVar "cs")))
(DTypeSig false "isInterior" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Comment") (TyCon "Bool")))))
(DFunDef false "isInterior" ((PVar "startLine") (PVar "endLine") (PVar "c")) (EBlock (DoLet false false (PVar "l") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "l") (EVar "startLine")) (EBinOp "<" (EVar "l") (EVar "endLine"))) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "endLine")) (EApp (EVar "not") (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c")))))))))
(DTypeSig false "isDataDeclF" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isDataDeclF" ((PRec "DData" ((rf "dataOrigin" PWild)) false)) (EVar "True"))
(DFunDef false "isDataDeclF" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "isDataDeclF") (EVar "inner")))
(DFunDef false "isDataDeclF" (PWild) (EVar "False"))
(DTypeSig false "isImportDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImportDecl" ((PCon "DUse" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isImportDecl" (PWild) (EVar "False"))
(DTypeSig false "isSingleNamedFieldData" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isSingleNamedFieldData" ((PRec "DData" ((rf "dataCtors" (PList (PCon "Variant" PWild (PCon "ConNamed" PWild PWild))))) false)) (EVar "True"))
(DFunDef false "isSingleNamedFieldData" (PWild) (EVar "False"))
(DTypeSig false "renderNamedFieldMulti" (TyFun (TyCon "FmtState") (TyFun (TyCon "Decl") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "FmtState"))))))
(DFunDef false "renderNamedFieldMulti" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false) (PVar "derivesOwnLine")) (EMatch (EApp (EApp (EVar "takeNVariantLines") (EVar "vlines")) (ELit (LInt 1))) (arm (PTuple (PVar "vlinesRest") PWild) () (ETuple (EApp (EVar "render") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "printNamedFieldData") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives")) (EVar "derivesOwnLine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "cs")) (EVar "vlinesRest")) (EVar "cursor")) (EVar "started")) (EVar "placed"))))))
(DFunDef false "renderNamedFieldMulti" ((PVar "st") (PVar "decl") PWild) (EApp (EApp (EApp (EVar "declDoc") (EVar "st")) (EApp (EVar "arrayFromList") (EListLit))) (EVar "decl")))
(DTypeSig false "commentAfterFields" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "Bool"))))))
(DFunDef false "commentAfterFields" ((PVar "srcLines") (PVar "headerLine") (PVar "decl") (PVar "interior")) (EBlock (DoLet false false (PVar "nFields") (EApp (EVar "namedFieldCount") (EVar "decl"))) (DoExpr (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "classifiedIdx") (EVar "t")) (EVar "nFields")))) (EApp (EApp (EApp (EApp (EVar "classifyIdxs") (EVar "headerLine")) (EVar "srcLines")) (ELit (LInt 0))) (EVar "interior")))))))
(DTypeSig false "classifiedIdx" (TyFun (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind")) (TyCon "Int")))
(DFunDef false "classifiedIdx" ((PTuple PWild (PVar "idx") PWild)) (EVar "idx"))
(DTypeSig false "namedFieldCount" (TyFun (TyCon "Decl") (TyCon "Int")))
(DFunDef false "namedFieldCount" ((PRec "DData" ((rf "dataCtors" (PList (PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))))) false)) (EApp (EVar "listLen") (EVar "fields")))
(DFunDef false "namedFieldCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "spliceInterior" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Comment"))))))))
(DFunDef false "spliceInterior" ((PVar "srcLines") (PVar "declStr") (PVar "startLine") (PVar "interior")) (EBlock (DoLet false false (PVar "outLines") (EApp (EVar "splitNl") (EVar "declStr"))) (DoLet false false (PVar "classified") (EApp (EApp (EApp (EApp (EVar "classifyIdxs") (EVar "startLine")) (EVar "srcLines")) (ELit (LInt 0))) (EVar "interior"))) (DoLet false false (PVar "groups") (EApp (EVar "groupRuns") (EVar "classified"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "attachInterior") (EVar "outLines")) (EVar "groups")) (ELit (LInt 0))) (arm (PTuple (PVar "newLines") (PVar "consumed")) () (ETuple (EApp (EVar "joinNl") (EVar "newLines")) (EVar "consumed")))))))
(DTypeSig false "nthLine" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "nthLine" ((PVar "srcLines") (PVar "n")) (EBlock (DoLet false false (PVar "i") (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 1))) (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "srcLines"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "srcLines")) (ELit (LString ""))))))
(DTypeSig false "isStandaloneSrc" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "Bool"))))
(DFunDef false "isStandaloneSrc" ((PVar "srcLines") (PVar "c")) (EBinOp "==" (EApp (EVar "commentCol") (EVar "c")) (EApp (EVar "leadingSpaceCount") (EApp (EApp (EVar "nthLine") (EVar "srcLines")) (EApp (EVar "commentLine") (EVar "c"))))))
(DData Private "CKind" () ((variant "CTrailing" (ConPos)) (variant "CStandalone" (ConPos))) ())
(DTypeSig false "classifyKind" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "CKind"))))
(DFunDef false "classifyKind" ((PVar "srcLines") (PVar "c")) (EIf (EApp (EApp (EVar "isStandaloneSrc") (EVar "srcLines")) (EVar "c")) (EVar "CStandalone") (EVar "CTrailing")))
(DTypeSig false "classifyIdxs" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))))))))
(DFunDef false "classifyIdxs" ((PVar "startLine") (PVar "srcLines") (PVar "eaten0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "eaten") (PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "classifyKind") (EVar "srcLines")) (EVar "c"))) (DoLet false false (PVar "idx") (EBinOp "-" (EBinOp "-" (EApp (EVar "commentLine") (EVar "c")) (EVar "startLine")) (EVar "eaten"))) (DoLet false false (PVar "eaten1") (EMatch (EVar "k") (arm (PCon "CStandalone") () (EBinOp "+" (EVar "eaten") (ELit (LInt 1)))) (arm (PCon "CTrailing") () (EVar "eaten")))) (DoExpr (EBinOp "::" (ETuple (EVar "c") (EVar "idx") (EVar "k")) (EApp (EApp (EVar "go") (EVar "eaten1")) (EVar "cs")))))))) (EApp (EApp (EVar "go") (EVar "eaten0")) (EVar "xs0"))))
(DTypeSig false "groupRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind")))))))
(DFunDef false "groupRuns" ((PList)) (EListLit))
(DFunDef false "groupRuns" ((PCons (PTuple (PVar "c") (PVar "i") (PVar "k")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "spanSameIdx") (EVar "i")) (EVar "rest")) (arm (PTuple (PVar "same") (PVar "rest2")) () (EBinOp "::" (ETuple (EVar "i") (EBinOp "::" (ETuple (EVar "c") (EVar "k")) (EApp (EApp (EVar "map") (EVar "dropIdx")) (EVar "same")))) (EApp (EVar "groupRuns") (EVar "rest2"))))))
(DTypeSig false "dropIdx" (TyFun (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind")) (TyTuple (TyCon "Comment") (TyCon "CKind"))))
(DFunDef false "dropIdx" ((PTuple (PVar "c") PWild (PVar "k"))) (ETuple (EVar "c") (EVar "k")))
(DTypeSig false "spanSameIdx" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))) (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind")))))))
(DFunDef false "spanSameIdx" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanSameIdx" ((PVar "i") (PCons (PTuple (PVar "c") (PVar "j") (PVar "k")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "j")) (EMatch (EApp (EApp (EVar "spanSameIdx") (EVar "i")) (EVar "rest")) (arm (PTuple (PVar "same") (PVar "rest2")) () (ETuple (EBinOp "::" (ETuple (EVar "c") (EVar "j") (EVar "k")) (EVar "same")) (EVar "rest2")))) (ETuple (EListLit) (EBinOp "::" (ETuple (EVar "c") (EVar "j") (EVar "k")) (EVar "rest")))))
(DTypeSig false "attachInterior" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment")))))))
(DFunDef false "attachInterior" ((PList) PWild PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "attachInterior" ((PCons (PVar "ln") (PVar "rest")) (PVar "groups") (PVar "idx")) (EMatch (EApp (EApp (EVar "takeGroupFor") (EVar "idx")) (EVar "groups")) (arm (PTuple (PVar "mine") (PVar "groupsRest")) () (EMatch (EApp (EApp (EApp (EVar "attachInterior") (EVar "rest")) (EVar "groupsRest")) (EBinOp "+" (EVar "idx") (ELit (LInt 1)))) (arm (PTuple (PVar "restLines") (PVar "consumed1")) () (EMatch (EVar "mine") (arm (PList) () (ETuple (EBinOp "::" (EVar "ln") (EVar "restLines")) (EVar "consumed1"))) (arm PWild () (EBlock (DoLet false false (PVar "standalone") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "isStandaloneP") (EVar "p")))) (EVar "mine"))) (DoLet false false (PVar "trailing") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isStandaloneP") (EVar "p"))))) (EVar "mine"))) (DoLet false false (PVar "ln1") (EApp (EApp (EVar "appendTrailingP") (EVar "ln")) (EVar "trailing"))) (DoLet false false (PVar "above") (EApp (EApp (EVar "standaloneLinesFor") (EVar "ln")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "standalone")))) (DoExpr (ETuple (EBinOp "++" (EVar "above") (EBinOp "::" (EVar "ln1") (EVar "restLines"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mine")) (EVar "consumed1"))))))))))))
(DTypeSig false "isStandaloneP" (TyFun (TyTuple (TyCon "Comment") (TyCon "CKind")) (TyCon "Bool")))
(DFunDef false "isStandaloneP" ((PTuple PWild (PCon "CStandalone"))) (EVar "True"))
(DFunDef false "isStandaloneP" ((PTuple PWild (PCon "CTrailing"))) (EVar "False"))
(DTypeSig false "appendTrailingP" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))) (TyCon "String"))))
(DFunDef false "appendTrailingP" ((PVar "ln") (PList)) (EVar "ln"))
(DFunDef false "appendTrailingP" ((PVar "ln") (PCons (PTuple (PVar "c") PWild) (PVar "rest"))) (EApp (EApp (EVar "appendTrailingP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ln"))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EApp (EVar "commentText") (EVar "c")))) (ELit (LString "")))) (EVar "rest")))
(DTypeSig false "takeGroupFor" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind")))))))))
(DFunDef false "takeGroupFor" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "takeGroupFor" ((PVar "idx") (PCons (PTuple (PVar "i") (PVar "cs")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "idx")) (ETuple (EVar "cs") (EVar "rest")) (ETuple (EListLit) (EBinOp "::" (ETuple (EVar "i") (EVar "cs")) (EVar "rest")))))
(DTypeSig false "standaloneLinesFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "standaloneLinesFor" ((PVar "ln") (PVar "cs")) (EBlock (DoLet false false (PVar "ind") (EApp (EVar "leadingSpaces") (EVar "ln"))) (DoLet false false (PVar "inside") (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EVar "trimLeft") (EVar "ln"))) (ELit (LString "}"))) (ELit (LString "  ")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EVar "ind") (EVar "inside")) (EApp (EVar "commentText") (EVar "c"))))) (EVar "cs")))))
(DTypeSig false "leadingSpaceCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "leadingSpaceCount" ((PVar "s")) (EApp (EApp (EApp (EVar "leadingSpaceCountGo") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "s"))))
(DTypeSig false "leadingSpaceCountGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leadingSpaceCountGo" ((PVar "src") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "leadingSpaces" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "leadingSpaces" ((PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "leadingSpaceCount") (EVar "s"))) (EVar "s")))
(DTypeSig false "dropConsumed" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Comment")))))
(DFunDef false "dropConsumed" ((PVar "cs") (PVar "consumed")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "anyLineEq") (EApp (EVar "commentLine") (EVar "c"))) (EVar "consumed"))))) (EVar "cs")))
(DTypeSig false "anyLineEq" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "Bool"))))
(DFunDef false "anyLineEq" (PWild (PList)) (EVar "False"))
(DFunDef false "anyLineEq" ((PVar "l") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "l")) (EVar "True") (EApp (EApp (EVar "anyLineEq") (EVar "l")) (EVar "cs"))))
(DTypeSig false "verbatimSpan" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "verbatimSpan" ((PVar "srcLines") (PVar "startLine") (PVar "endLine")) (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "spanLines") (EVar "srcLines")) (EVar "startLine")) (EVar "endLine"))))
(DTypeSig false "spanLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spanLines" ((PVar "srcLines") (PVar "startLine") (PVar "endLine")) (EApp (EApp (EApp (EApp (EVar "spanGo") (EVar "srcLines")) (EApp (EApp (EVar "min") (EApp (EVar "arrayLength") (EVar "srcLines"))) (EVar "endLine"))) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "startLine"))) (EListLit)))
(DTypeSig false "spanGo" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "spanGo" ((PVar "srcLines") (PVar "idx0") (PVar "lo") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "idx") (PVar "acc")) (EIf (EBinOp "<" (EVar "idx") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "idx") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "idx") (ELit (LInt 1)))) (EVar "srcLines")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "idx0")) (EVar "acc0"))))
(DTypeSig false "splitByEndLine" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Comment"))))))
(DFunDef false "splitByEndLine" ((PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitByEndLine" ((PCons (PVar "c") (PVar "rest")) (PVar "endLine")) (EIf (EBinOp ">" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")) (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EMatch (EApp (EApp (EVar "splitByEndLine") (EVar "rest")) (EApp (EApp (EVar "max") (EVar "endLine")) (EApp (EVar "commentEndLine") (EVar "c")))) (arm (PTuple (PVar "mine") (PVar "after")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "after"))))))
(DTypeSig false "commentEndLine" (TyFun (TyCon "Comment") (TyCon "Int")))
(DFunDef false "commentEndLine" ((PVar "c")) (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "countNl") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "appendAfterComments" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "FmtState"))))
(DFunDef false "appendAfterComments" ((PCon "FmtState" (PVar "p") (PVar "c") (PVar "v") (PVar "cur") (PVar "s") (PVar "pl")) (PVar "after")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "p")) (EBinOp "++" (EVar "c") (EVar "after"))) (EVar "v")) (EVar "cur")) (EVar "s")) (EVar "pl")))
(DTypeSig false "toPComment" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "PComment"))))
(DFunDef false "toPComment" ((PVar "srcLines") (PVar "c")) (EApp (EApp (EApp (EApp (EVar "PComment") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EVar "commentCol") (EVar "c"))) (EApp (EVar "commentText") (EVar "c"))) (EApp (EApp (EVar "isStandaloneSrc") (EVar "srcLines")) (EVar "c"))))
(DTypeSig false "anyCommaWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Bool")))))
(DFunDef false "anyCommaWithin" ((PVar "lo") (PVar "hi") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "l") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "l") (EVar "lo")) (EBinOp "<=" (EVar "l") (EVar "hi"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "stepDecl" (TyFun (TyCon "FmtState") (TyFun (TyCon "FmtInput") (TyFun (TyCon "Subject") (TyFun (TyCon "DeclPos") (TyCon "FmtState"))))))
(DFunDef false "stepDecl" ((PVar "st") (PVar "input") (PVar "subject") (PVar "dp")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "declPosLine") (EVar "dp"))) (DoLet false false (PVar "endLine") (EApp (EVar "declPosEndLine") (EVar "dp"))) (DoLet false false (PVar "st1") (EApp (EApp (EVar "flushBefore") (EVar "st")) (EVar "line"))) (DoExpr (EMatch (EVar "st1") (arm (PCon "FmtState" (PVar "pieces1") (PVar "cs1") (PVar "vlines1") (PVar "cursor1") (PVar "started1") (PVar "placed1")) () (EMatch (EApp (EApp (EVar "splitByEndLine") (EVar "cs1")) (EVar "endLine")) (arm (PTuple (PVar "mine") (PVar "after")) () (EBlock (DoLet false false (PVar "stSpan") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces1")) (EVar "mine")) (EVar "vlines1")) (EVar "cursor1")) (EVar "started1")) (EVar "placed1"))) (DoLet false false (PVar "stOut") (EApp (EApp (EApp (EApp (EApp (EVar "stepDeclSpan") (EVar "stSpan")) (EVar "input")) (EVar "subject")) (EVar "line")) (EVar "endLine"))) (DoExpr (EApp (EApp (EVar "appendAfterComments") (EVar "stOut")) (EVar "after")))))))))))
(DTypeSig false "stepDeclSpan" (TyFun (TyCon "FmtState") (TyFun (TyCon "FmtInput") (TyFun (TyCon "Subject") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState")))))))
(DFunDef false "stepDeclSpan" ((PCon "FmtState" (PVar "pieces0") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "input") (PCon "Subject" (PVar "decl") (PVar "changedFrom")) (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EApp (EApp (EVar "blankLineIfNeeded") (EVar "pieces0")) (EVar "line")) (EVar "cursor")) (EVar "started"))) (DoLet false false (PVar "st") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EListLit)) (EVar "cs")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (DoLet false true (PVar "print") (ELam ((PVar "d")) (EIf (EApp (EVar "isDataDeclF") (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "stepAttributedData") (EVar "st")) (EFieldAccess (EVar "input") "srcLines")) (EVar "d")) (EVar "line")) (EVar "endLine")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stepExprDecl") (EVar "st")) (EFieldAccess (EVar "input") "srcLines")) (EFieldAccess (EVar "input") "commas")) (EVar "d")) (EVar "line")) (EVar "endLine"))))) (DoLet false false (PCon "FmtState" (PVar "own") (PVar "csRest") (PVar "vlinesRest") (PVar "cursor2") (PVar "started2") (PVar "placed2")) (EApp (EVar "print") (EVar "decl"))) (DoLet false false (PVar "commented") (EMatch (EVar "changedFrom") (arm (PCon "Some" (PVar "original")) ((GBool (EApp (EVar "isNonEmptyL") (EVar "cs")))) (EApp (EVar "fmtPieces") (EApp (EVar "print") (EVar "original")))) (arm PWild () (EVar "own")))) (DoLet false false (PVar "source") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verbatimDecl") (EFieldAccess (EVar "input") "srcLines")) (EVar "pieces0")) (EVar "cursor")) (EVar "line")) (EVar "endLine")) (EVar "cs"))) (DoLet false false (PVar "faithful") (EBinOp "&&" (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "cs")) (EApp (EApp (EVar "commentsKept") (EVar "source")) (EApp (EVar "printedText") (EVar "commented")))) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "input") "readBack")) (EApp (EApp (EVar "sameProgram") (EListLit (EVar "decl"))) (EApp (EVar "printedText") (EVar "own")))))) (DoExpr (EIf (EVar "faithful") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "++" (EVar "own") (EVar "pieces"))) (EVar "csRest")) (EVar "vlinesRest")) (EVar "cursor2")) (EVar "started2")) (EVar "placed2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EVar "source") (EVar "pieces")))) (EListLit)) (EVar "vlinesRest")) (EApp (EApp (EVar "max") (EVar "endLine")) (EApp (EVar "lastCommentLine") (EVar "cs")))) (EVar "True")) (EBinOp "+" (EVar "placed") (EApp (EVar "listLen") (EVar "cs"))))))))
(DTypeSig false "printedText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "printedText" ((PVar "pieces")) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EVar "pieces"))))
(DTypeSig false "lastCommentLine" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "Int")))
(DFunDef false "lastCommentLine" ((PVar "cs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "l") (PVar "c")) (EApp (EApp (EVar "max") (EVar "l")) (EApp (EVar "commentEndLine") (EVar "c"))))) (ELit (LInt 0))) (EVar "cs")))
(DTypeSig false "verbatimDecl" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "String"))))))))
(DFunDef false "verbatimDecl" ((PVar "srcLines") (PVar "pieces") (PVar "cursor") (PVar "line") (PVar "endLine") (PVar "cs")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "verbatimSpan") (EVar "srcLines")) (EVar "line")) (EApp (EApp (EVar "max") (EVar "endLine")) (EApp (EVar "lastCommentLine") (EVar "cs"))))) (DoExpr (EMatch (EVar "pieces") (arm (PCons PWild (PCons (PVar "comment") PWild)) ((GBool (EBinOp "==" (EVar "cursor") (EVar "line")))) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EVar "splitNl") (EVar "comment"))))) (DoExpr (EApp (EVar "trimLeft") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "shared"))) (EApp (EVar "stringLength") (EVar "whole"))) (EVar "whole")))))) (arm PWild () (EVar "whole"))))))
(DTypeSig false "stepExprDecl" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState"))))))))
(DFunDef false "stepExprDecl" ((PCon "FmtState" (PVar "pieces2") (PVar "cs1") (PVar "vlines1") (PVar "_cursor1") (PVar "_started1") (PVar "placed1")) (PVar "srcLines") (PVar "commas") (PVar "decl") (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "interior") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs1"))) (DoExpr (EApp (EApp (EVar "setComments") (EApp (EApp (EVar "map") (EApp (EVar "toPComment") (EVar "srcLines"))) (EVar "interior"))) (EBinOp "+" (EVar "endLine") (ELit (LInt 1))))) (DoExpr (EApp (EVar "setImportForced") (EBinOp "&&" (EApp (EVar "isImportDecl") (EVar "decl")) (EApp (EApp (EApp (EVar "anyCommaWithin") (EVar "line")) (EVar "endLine")) (EVar "commas"))))) (DoLet false false (PVar "declStr0") (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "decl")))) (DoLet false false (PVar "leftover") (EApp (EVar "takeLeftoverComments") (ELit LUnit))) (DoLet false false (PVar "placedNow") (EApp (EVar "commentsPlaced") (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "leftover")) (EBlock (DoLet false false (PVar "inSpan") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "<=" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")))) (EVar "cs1"))) (DoLet false false (PVar "csRest") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp ">" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")))) (EVar "cs1"))) (DoLet false false (PVar "pieces3") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EApp (EApp (EVar "verbatimSpan") (EVar "srcLines")) (EVar "line")) (EVar "endLine")) (EVar "pieces2")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces3")) (EVar "csRest")) (EVar "vlines1")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EVar "placed1") (EApp (EVar "listLen") (EVar "inSpan")))))) (EBlock (DoLet false false (PVar "cs3") (EApp (EApp (EVar "dropConsumed") (EVar "cs1")) (EVar "interior"))) (DoExpr (EMatch (EApp (EApp (EVar "takeTrailing") (EVar "cs3")) (EVar "endLine")) (arm (PTuple (PVar "trailing") (PVar "csRest")) () (EBlock (DoLet false false (PVar "pieces4") (EApp (EApp (EVar "appendTrailing") (EBinOp "::" (EVar "declStr0") (EVar "pieces2"))) (EVar "trailing"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EVar "pieces4"))) (EVar "csRest")) (EVar "vlines1")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EBinOp "+" (EVar "placed1") (EVar "placedNow")) (EApp (EVar "listLen") (EVar "trailing"))))))))))))))
(DTypeSig false "stepAttributedData" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState")))))))
(DFunDef false "stepAttributedData" ((PVar "st") (PVar "srcLines") (PAs "d" (PRec "DData" () false)) (PVar "line") (PVar "endLine")) (EApp (EApp (EApp (EApp (EApp (EVar "stepDataDecl") (EVar "st")) (EVar "srcLines")) (EVar "d")) (EVar "line")) (EVar "endLine")))
(DFunDef false "stepAttributedData" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "srcLines") (PVar "decl") (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "bareDecl") (EVar "decl"))) (DoLet false false (PVar "nameLine") (EMatch (EApp (EVar "declNameLoc") (EVar "bare")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "l") PWild PWild PWild)) () (EVar "l")) (arm (PCon "None") () (EVar "line")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "nameLine")))) (EVar "cs")) (EBlock (DoLet false false (PTuple (PVar "vlinesRest") PWild) (EApp (EApp (EVar "takeNVariantLines") (EVar "vlines")) (EApp (EVar "variantCount") (EVar "bare")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EApp (EApp (EVar "verbatimSpan") (EVar "srcLines")) (EVar "line")) (EVar "endLine")) (EVar "pieces")))) (EListLit)) (EVar "vlinesRest")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EVar "placed") (EApp (EVar "listLen") (EVar "cs")))))) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "decl")))) (DoLet false false (PVar "attrsLength") (EBinOp "-" (EApp (EVar "stringLength") (EVar "whole")) (EApp (EVar "stringLength") (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "bare")))))) (DoLet false false (PVar "attrs") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "attrsLength")) (EVar "whole"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "stepDataDecl") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (EVar "attrs") (EVar "pieces"))) (EVar "cs")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (EVar "srcLines")) (EVar "bare")) (EVar "nameLine")) (EVar "endLine"))))))))
(DTypeSig false "variantCount" (TyFun (TyCon "Decl") (TyCon "Int")))
(DFunDef false "variantCount" ((PRec "DData" ((rf "dataCtors" None)) false)) (EApp (EVar "listLen") (EVar "dataCtors")))
(DFunDef false "variantCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "stepDataDecl" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState")))))))
(DFunDef false "stepDataDecl" ((PCon "FmtState" (PVar "pieces2") (PVar "cs1") (PVar "vlines1") (PVar "cursor1") (PVar "started1") (PVar "placed1")) (PVar "srcLines") (PVar "decl") (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "variantLine") (EMatch (EVar "vlines1") (arm (PCons (PVar "vl") PWild) () (EVar "vl")) (arm (PList) () (EVar "line")))) (DoLet false false (PVar "fieldComments") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "commentLine") (EVar "c")) (EVar "variantLine")))) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isStrictInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs1")))) (DoLet false false (PVar "nfMulti") (EBinOp "&&" (EApp (EVar "isSingleNamedFieldData") (EVar "decl")) (EApp (EVar "isNonEmptyL") (EVar "fieldComments")))) (DoLet false false (PVar "headerLine") (EIf (EVar "nfMulti") (EVar "variantLine") (EVar "line"))) (DoLet false false (PVar "strictInterior") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isStrictInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs1"))) (DoLet false false (PVar "derivesOwnLine") (EBinOp "&&" (EVar "nfMulti") (EApp (EApp (EApp (EApp (EVar "commentAfterFields") (EVar "srcLines")) (EVar "headerLine")) (EVar "decl")) (EVar "strictInterior")))) (DoExpr (EMatch (EApp (EApp (EVar "takeTrailing") (EVar "cs1")) (EVar "endLine")) (arm (PTuple (PVar "trailing") (PVar "csNoTrail")) () (EBlock (DoLet false false (PVar "st2") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces2")) (EVar "csNoTrail")) (EVar "vlines1")) (EVar "cursor1")) (EVar "started1")) (EVar "placed1"))) (DoLet false false (PVar "rendered") (EIf (EVar "nfMulti") (EApp (EApp (EApp (EVar "renderNamedFieldMulti") (EVar "st2")) (EVar "decl")) (EVar "derivesOwnLine")) (EApp (EApp (EApp (EVar "declDoc") (EVar "st2")) (EVar "srcLines")) (EVar "decl")))) (DoExpr (EMatch (EVar "rendered") (arm (PTuple (PVar "declStr0") (PCon "FmtState" (PVar "pieces3") (PVar "cs3") (PVar "vlines3") (PVar "_cursor3") (PVar "_started3") (PVar "placed3"))) () (EBlock (DoLet false false (PVar "interior") (EIf (EVar "nfMulti") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isStrictInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs3")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "spliceInterior") (EVar "srcLines")) (EVar "declStr0")) (EVar "headerLine")) (EVar "interior")) (arm (PTuple (PVar "declStr") (PVar "consumed")) () (EBlock (DoLet false false (PVar "cs3b") (EApp (EApp (EVar "dropConsumed") (EVar "cs3")) (EVar "consumed"))) (DoLet false false (PVar "pieces4") (EApp (EApp (EVar "appendTrailing") (EBinOp "::" (EVar "declStr") (EVar "pieces3"))) (EVar "trailing"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EVar "pieces4"))) (EVar "cs3b")) (EVar "vlines3")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EBinOp "+" (EVar "placed3") (EApp (EVar "listLen") (EVar "consumed"))) (EApp (EVar "listLen") (EVar "trailing")))))))))))))))))))
(DTypeSig false "isStrictInterior" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Comment") (TyCon "Bool")))))
(DFunDef false "isStrictInterior" ((PVar "startLine") (PVar "endLine") (PVar "c")) (EBlock (DoLet false false (PVar "l") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "l") (EVar "startLine")) (EBinOp "<" (EVar "l") (EVar "endLine"))) (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c")))))))
(DTypeSig false "walkDecls" (TyFun (TyCon "FmtState") (TyFun (TyCon "FmtInput") (TyFun (TyApp (TyCon "List") (TyCon "Subject")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyCon "FmtState"))))))
(DFunDef false "walkDecls" ((PVar "st0") (PVar "input") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PVar "st") (PList) PWild) (EVar "st")) (clause ((PVar "st") PWild (PList)) (EVar "st")) (clause ((PVar "st") (PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "stepDecl") (EVar "st")) (EVar "input")) (EVar "d")) (EVar "p"))) (EVar "ds")) (EVar "ps"))))) (EApp (EApp (EApp (EVar "go") (EVar "st0")) (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "formatSubjects" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Subject")) (TyFun (TyCon "ParsedSource") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "formatSubjects" ((PVar "readBack") (PVar "subjects") (PVar "parsed") (PVar "src")) (EBlock (DoLet false false (PVar "positions") (EApp (EVar "parsedPositions") (EVar "parsed"))) (DoLet false false (PVar "commas") (EApp (EVar "metadataTrailingCommas") (EApp (EVar "parsedMetadata") (EVar "parsed")))) (DoLet false false (PVar "comments") (EApp (EVar "collectComments") (EVar "src"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "positionsDecls") (EVar "positions"))) (EApp (EVar "listLen") (EVar "subjects"))) (EApp (EVar "panic") (ELit (LString "medaka fmt: internal error — declaration positions do not line up with the declarations; refusing to format"))) (EBlock (DoExpr (EApp (EVar "setTrailingCommas") (EVar "commas"))) (DoExpr (EApp (EVar "setUnitStarts") (EApp (EVar "metadataUnitStarts") (EApp (EVar "parsedMetadata") (EVar "parsed"))))) (DoLet false false (PVar "st0") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EListLit)) (EVar "comments")) (EApp (EVar "positionsVariantLines") (EVar "positions"))) (ELit (LInt 0))) (EVar "False")) (ELit (LInt 0)))) (DoLet false false (PVar "input") (ERecordCreate "FmtInput" ((fa "srcLines" (EApp (EVar "arrayFromList") (EApp (EVar "splitNl") (EVar "src")))) (fa "commas" (EVar "commas")) (fa "readBack" (EVar "readBack"))))) (DoLet false false (PVar "walked") (EApp (EApp (EApp (EApp (EVar "walkDecls") (EVar "st0")) (EVar "input")) (EVar "subjects")) (EApp (EVar "positionsDecls") (EVar "positions")))) (DoLet false false (PCon "FmtState" (PVar "pieces") PWild PWild PWild PWild (PVar "placed")) (EApp (EVar "drainAll") (EVar "walked"))) (DoExpr (EApp (EApp (EVar "checkCommentCount") (EApp (EVar "listLen") (EVar "comments"))) (EVar "placed"))) (DoExpr (EApp (EApp (EVar "restoreVerbatimLiterals") (EVar "src")) (EApp (EVar "printedText") (EVar "pieces")))))))))
(DTypeSig false "checkCommentCount" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "checkCommentCount" ((PVar "total") (PVar "placed")) (EIf (EBinOp "/=" (EVar "total") (EVar "placed")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fmt: internal error — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " comments in, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placed")))) (ELit (LString " placed; refusing to write output that would lose a comment")))) (ELit LUnit)))
(DTypeSig false "drainAll" (TyFun (TyCon "FmtState") (TyCon "FmtState")))
(DFunDef false "drainAll" ((PCon "FmtState" (PVar "pieces") (PList) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EListLit)) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed")))
(DFunDef false "drainAll" ((PCon "FmtState" (PVar "pieces") (PCons (PVar "c") (PVar "rest")) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed"))) (EApp (EVar "drainAll") (EApp (EApp (EVar "emitComment") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "rest")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (EVar "c"))))
(DTypeSig true "formatSource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "formatSource" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EApp (EVar "formatSourcePairs") (EVar "src")) (EVar "toks")) (EVar "pairs")))))
(DTypeSig true "formatSourcePairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "String")))))
(DFunDef false "formatSourcePairs" ((PVar "src") (PVar "toks") (PVar "pairs")) (EMatch (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Some" (PVar "parsed")) () (EApp (EApp (EVar "formatParsed") (EVar "src")) (EVar "parsed"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "parse error"))))))
(DTypeSig true "formatParsed" (TyFun (TyCon "String") (TyFun (TyCon "ParsedSource") (TyCon "String"))))
(DFunDef false "formatParsed" ((PVar "src0") (PVar "parsed0")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PVar "src") (PVar "parsed")) (EBlock (DoLet false false (PVar "formatted") (EApp (EApp (EVar "formatOnce") (EVar "src")) (EVar "parsed"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EVar "formatted") (EVar "src"))) (EVar "formatted") (EBlock (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "formatted")) (EApp (EApp (EVar "map") (ELam ((PVar "again")) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "formatted")) (EVar "again")))) (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "formatted")) (EVar "toks")) (EVar "pairs")))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "passLimit")) (EVar "src0")) (EVar "parsed0"))))
(DTypeSig false "passLimit" (TyCon "Int"))
(DFunDef false "passLimit" () (ELit (LInt 4)))
(DTypeSig false "formatOnce" (TyFun (TyCon "String") (TyFun (TyCon "ParsedSource") (TyCon "String"))))
(DFunDef false "formatOnce" ((PVar "src") (PVar "parsed")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "parsedDecls") (EVar "parsed"))) (DoLet false false (PVar "subjects") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "Subject") (EVar "d")) (EVar "None")))) (EVar "decls"))) (DoLet false false (PVar "formatted") (EApp (EApp (EApp (EApp (EVar "formatSubjects") (EVar "False")) (EVar "subjects")) (EVar "parsed")) (EVar "src"))) (DoExpr (EIf (EApp (EApp (EVar "sameProgram") (EVar "decls")) (EVar "formatted")) (EVar "formatted") (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EApp (EApp (EVar "formatSubjects") (EVar "True")) (EVar "subjects")) (EVar "parsed")) (EVar "src"))) (DoExpr (EIf (EApp (EApp (EVar "sameProgram") (EVar "decls")) (EVar "checked")) (EVar "checked") (EApp (EVar "panic") (ELit (LString "medaka fmt: internal error — the formatted text is not the program that was read; refusing to produce it"))))))))))
(DTypeSig true "formatRewritten" (TyFun (TyCon "String") (TyFun (TyCon "ParsedSource") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "String"))))))
(DFunDef false "formatRewritten" ((PVar "src") (PVar "parsed") (PVar "rewritten")) (EBlock (DoLet false true (PVar "subject") (ELam ((PVar "original")) (ELam ((PTuple (PVar "now") (PVar "changed"))) (EApp (EApp (EVar "Subject") (EVar "now")) (EIf (EVar "changed") (EApp (EVar "Some") (EVar "original")) (EVar "None")))))) (DoLet false false (PVar "subjects") (EApp (EApp (EApp (EVar "zipWith") (EVar "subject")) (EApp (EVar "parsedDecls") (EVar "parsed"))) (EVar "rewritten"))) (DoLet false false (PVar "formatted") (EApp (EApp (EApp (EApp (EVar "formatSubjects") (EVar "True")) (EVar "subjects")) (EVar "parsed")) (EVar "src"))) (DoLet false false (PVar "now") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "rewritten"))) (DoExpr (EIf (EApp (EApp (EVar "sameProgram") (EVar "now")) (EVar "formatted")) (EApp (EVar "Ok") (EVar "formatted")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "map") (EVar "declPosLine")) (EApp (EVar "positionsDecls") (EApp (EVar "parsedPositions") (EVar "parsed"))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "firstChanged") (EVar "now")) (EVar "formatted")) (EVar "lines")))))))))
(DTypeSig false "firstChanged" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "firstChanged" ((PVar "decls") (PVar "text") (PVar "lines")) (EBlock (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoLet false false (PVar "again") (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "text")) (EVar "toks")) (EVar "pairs")))) (DoLet false false (PVar "same") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "sameDecl") (EVar "a")) (EVar "b")))) (EVar "decls")) (EVar "again"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "head") (EVar "lines")))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "first")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "kept") PWild)) (EApp (EVar "not") (EVar "kept")))) (EApp (EApp (EVar "zip") (EVar "same")) (EVar "lines"))))))))
(DTypeSig true "formatSourceChecked" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "String"))))))
(DFunDef false "formatSourceChecked" ((PVar "src") (PVar "toks") (PVar "pairs")) (EMatch (EApp (EApp (EApp (EVar "prescanErrorPairs") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Some" (PVar "parsed")) () (EApp (EVar "Ok") (EApp (EApp (EVar "formatParsed") (EVar "src")) (EVar "parsed")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EApp (EVar "formatSourcePairs") (EVar "src")) (EVar "toks")) (EVar "pairs")))) (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "src")) (EVar "toks")) (EVar "pairs"))))))))
(DTypeSig true "formattedParseFault" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formattedParseFault" ((PVar "formatted")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "formatted")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EVar "parseErrorMessage") (EVar "e")))) (arm (PCon "Ok" PWild) () (EVar "None"))))))
(DTypeSig false "isTripleStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isTripleStringAt" ((PVar "src") (PVar "pos")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3)))) (EVar "src")) (ELit (LString "\"\"\""))))
(DTypeSig false "isRawStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isRawStringAt" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "opening") (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "src"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "opening") (ELit (LString "r\""))) (EBinOp "==" (EVar "opening") (ELit (LString "r#")))))))
(DTypeSig false "stringLitSpans" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "stringLitSpans" ((PList) PWild) (EListLit))
(DFunDef false "stringLitSpans" (PWild (PList)) (EListLit))
(DFunDef false "stringLitSpans" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EMatch (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) () (EBinOp "::" (ETuple (EVar "s") (EVar "end")) (EBinOp "++" (EVar "inner") (EApp (EApp (EVar "stringLitSpans") (EVar "ts2")) (EVar "ps2")))))))
(DFunDef false "stringLitSpans" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps")))
(DTypeSig false "interpLitBody" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "interpLitBody" ((PList) PWild) (EVar "None"))
(DFunDef false "interpLitBody" (PWild (PList)) (EVar "None"))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpEnd" PWild) (PVar "ts")) (PCons (PTuple PWild (PVar "e")) (PVar "ps"))) (EApp (EVar "Some") (ETuple (EVar "e") (EListLit) (EVar "ts") (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "nend") (PVar "nested") (PVar "ts2") (PVar "ps2")) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts3") (PVar "ps3"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "nend")) (EBinOp "++" (EVar "nested") (EVar "inner"))) (EVar "ts3") (EVar "ps3")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts2")) (EVar "ps2"))))))))
(DFunDef false "interpLitBody" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")))
(DTypeSig false "verbatimLitInfo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "verbatimLitInfo" (PWild (PList)) (EListLit))
(DFunDef false "verbatimLitInfo" ((PVar "src") (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ls"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSlice") (EVar "s")) (EVar "e")) (EVar "src"))) (DoLet false false (PVar "keep") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isTripleStringAt") (EVar "src")) (EVar "s")) (EApp (EApp (EVar "isRawStringAt") (EVar "src")) (EVar "s"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "text"))) (EApp (EVar "not") (EApp (EVar "holdsHidden") (EVar "text")))))) (DoExpr (EBinOp "::" (ETuple (EVar "keep") (EIf (EVar "keep") (EVar "text") (ELit (LString "")))) (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EVar "ls"))))))
(DTypeSig false "holdsHidden" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsHidden" ((PVar "text")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "hiddenInSource") (EApp (EVar "charCode") (EVar "c"))))) (EApp (EVar "stringToChars") (EVar "text"))))
(DTypeSig false "tripleStringSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "True") (PVar "raw")) (PVar "is")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ss"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e") (EVar "raw")) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss"))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "False") PWild) (PVar "is")) (PCons PWild (PVar "ss"))) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss")))
(DFunDef false "tripleStringSubs" (PWild PWild) (EListLit))
(DTypeSig false "applyTripleSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "applyTripleSubs" ((PVar "subs") (PVar "out")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "subs")) (EVar "out")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "applyTripleGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "applyTripleGo" ((PList) (PVar "out") (PVar "cursor") (PVar "acc")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EApp (EVar "stringLength") (EVar "out"))) (EVar "out")) (EVar "acc"))))
(DFunDef false "applyTripleGo" ((PCons (PTuple (PVar "s") (PVar "e") (PVar "raw")) (PVar "rest")) (PVar "out") (PVar "cursor") (PVar "acc")) (EIf (EBinOp "<" (EVar "s") (EVar "cursor")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "cursor")) (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "e")) (EBinOp "::" (EVar "raw") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EVar "s")) (EVar "out")) (EVar "acc"))))))
(DTypeSig false "mayHaveRestorable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "mayHaveRestorable" ((PVar "src")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\"\"\""))) (EVar "src"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r\""))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r#"))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "src")))))
(DTypeSig false "restoreVerbatimLiterals" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "restoreVerbatimLiterals" ((PVar "src") (PVar "formatted")) (EMatch (EApp (EVar "mayHaveRestorable") (EVar "src")) (arm (PCon "False") () (EVar "formatted")) (arm (PCon "True") () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "origToks") (PVar "origSpans")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted")) (arm (PTuple (PVar "fmtToks") (PVar "fmtSpans")) () (EBlock (DoLet false false (PVar "origInfo") (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EApp (EApp (EVar "stringLitSpans") (EVar "origToks")) (EVar "origSpans")))) (DoLet false false (PVar "fmtStrSpans") (EApp (EApp (EVar "stringLitSpans") (EVar "fmtToks")) (EVar "fmtSpans"))) (DoExpr (EApp (EApp (EVar "applyTripleSubs") (EApp (EApp (EVar "tripleStringSubs") (EVar "origInfo")) (EVar "fmtStrSpans"))) (EVar "formatted")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Decl" true) (mem "Loc" true) (mem "bareDecl" false) (mem "declNameLoc" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "render" false) (mem "printDecl" false) (mem "printDataDeclCommented" false) (mem "printNamedFieldData" false) (mem "PComment" true) (mem "setComments" false) (mem "takeLeftoverComments" false) (mem "commentsPlaced" false) (mem "setTrailingCommas" false) (mem "setImportForced" false) (mem "setUnitStarts" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "Comment" false) (mem "commentLine" false) (mem "commentCol" false) (mem "commentText" false) (mem "collectComments" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseSourceSyntaxPairs" false) (mem "parseResultPairs" false) (mem "prescanErrorPairs" false) (mem "ParseError" true) (mem "DeclPos" false) (mem "positionsDecls" false) (mem "positionsVariantLines" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParsedSource" false) (mem "parsedDecls" false) (mem "parsedPositions" false) (mem "parsedMetadata" false) (mem "metadataTrailingCommas" false) (mem "metadataUnitStarts" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("tools" "fmt_faithful") ((mem "commentsKept" false) (mem "sameDecl" false) (mem "sameProgram" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenInSource" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false) (mem "zip" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "trimLeft" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false) (mem "reverseL" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "filterList" false) (mem "splitNl" false) (mem "joinNl" false))))
(DData Public "FmtMode" () ((variant "FmtWrite" (ConPos)) (variant "FmtStdout" (ConPos)) (variant "FmtCheck" (ConPos))) ())
(DData Private "FmtState" () ((variant "FmtState" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyCon "Bool") (TyCon "Int")))) ())
(DTypeSig false "fmtPieces" (TyFun (TyCon "FmtState") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fmtPieces" ((PCon "FmtState" (PVar "pieces") PWild PWild PWild PWild PWild)) (EVar "pieces"))
(DData Private "FmtInput" () ((variant "FmtInput" (ConNamed (field "srcLines" (TyApp (TyCon "Array") (TyCon "String"))) (field "commas" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "readBack" (TyCon "Bool"))))) ())
(DData Private "Subject" () ((variant "Subject" (ConPos (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Decl"))))) ())
(DTypeSig false "countNl" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "countNl" ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "countNlChars") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (EVar "s")))) (ELit (LInt 0))))
(DTypeSig false "countNlChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "countNlChars" ((PVar "src") (PVar "i") (PVar "n") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EApp (EVar "countNlChars") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "countNlChars") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "charAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "src") (PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src")))
(DTypeSig false "isSingleLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSingleLine" ((PVar "s")) (EBinOp "==" (EApp (EVar "countNl") (EVar "s")) (ELit (LInt 0))))
(DTypeSig false "blankLineIfNeeded" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "blankLineIfNeeded" ((PVar "pieces") (PVar "targetLine") (PVar "cursor") (PVar "started")) (EIf (EBinOp "&&" (EVar "started") (EBinOp ">=" (EBinOp "-" (EVar "targetLine") (EVar "cursor")) (ELit (LInt 2)))) (EBinOp "::" (ELit (LString "\n")) (EVar "pieces")) (EVar "pieces")))
(DTypeSig false "emitComment" (TyFun (TyCon "FmtState") (TyFun (TyCon "Comment") (TyCon "FmtState"))))
(DFunDef false "emitComment" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "c")) (EBlock (DoLet false false (PVar "pieces1") (EApp (EApp (EApp (EApp (EVar "blankLineIfNeeded") (EVar "pieces")) (EApp (EVar "commentLine") (EVar "c"))) (EVar "cursor")) (EVar "started"))) (DoLet false false (PVar "pieces2") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EVar "pieces1")))) (DoLet false false (PVar "nls") (EApp (EVar "countNl") (EApp (EVar "commentText") (EVar "c")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces2")) (EVar "cs")) (EVar "vlines")) (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EVar "nls"))) (EVar "True")) (EBinOp "+" (EVar "placed") (ELit (LInt 1)))))))
(DTypeSig false "flushBefore" (TyFun (TyCon "FmtState") (TyFun (TyCon "Int") (TyCon "FmtState"))))
(DFunDef false "flushBefore" ((PCon "FmtState" (PVar "pieces") (PList) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EListLit)) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed")))
(DFunDef false "flushBefore" ((PCon "FmtState" (PVar "pieces") (PCons (PVar "c") (PVar "rest")) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "line")) (EIf (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "line")) (EApp (EApp (EVar "flushBefore") (EApp (EApp (EVar "emitComment") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "rest")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (EVar "c"))) (EVar "line")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EBinOp "::" (EVar "c") (EVar "rest"))) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))))
(DTypeSig false "takeNVariantLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "takeNVariantLines" ((PVar "vlines") (PVar "k")) (EApp (EApp (EApp (EVar "takeNVarGo") (EVar "vlines")) (EVar "k")) (EListLit)))
(DTypeSig false "takeNVarGo" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "takeNVarGo" ((PVar "vlines") (PVar "k") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ETuple (EVar "vlines") (EApp (EVar "reverseL") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "vlines") (arm (PList) () (ETuple (EVar "vlines") (EApp (EVar "reverseL") (EVar "acc")))) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EApp (EApp (EVar "takeNVarGo") (EVar "rest")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takeBefore" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment"))))))
(DFunDef false "takeBefore" ((PVar "cs") (PVar "line")) (EApp (EApp (EApp (EVar "takeBeforeGo") (EVar "cs")) (EVar "line")) (EListLit)))
(DTypeSig false "takeBeforeGo" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment")))))))
(DFunDef false "takeBeforeGo" ((PList) PWild (PVar "acc")) (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EListLit)))
(DFunDef false "takeBeforeGo" ((PCons (PVar "c") (PVar "rest")) (PVar "line") (PVar "acc")) (EIf (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "line")) (EApp (EApp (EApp (EVar "takeBeforeGo") (EVar "rest")) (EVar "line")) (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EVar "acc"))) (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EBinOp "::" (EVar "c") (EVar "rest")))))
(DTypeSig false "takeVariantTrailing" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment"))))))))
(DFunDef false "takeVariantTrailing" ((PVar "srcLines") (PVar "cs0") (PVar "line") (PVar "next")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "endsVariant") (EVar "c")) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "leftover")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EVar "more")) (EVar "leftover")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "cs")) (ETuple (EListLit) (EVar "cs")))) (lgb "endsVariant" (clause ((PVar "c")) (EBinOp "&&" (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "line")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isStandaloneSrc") (EVar "srcLines")) (EVar "c"))) (EApp (EApp (EVar "optionOr") (EVar "True")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EApp (EVar "commentLine") (EVar "c"))))) (EVar "next"))))))))) (EApp (EVar "go") (EVar "cs0"))))
(DTypeSig false "vcommentsFor" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Comment")))))))
(DFunDef false "vcommentsFor" (PWild (PVar "cs") (PList)) (ETuple (EListLit) (EVar "cs")))
(DFunDef false "vcommentsFor" ((PVar "srcLines") (PVar "cs") (PCons (PVar "l") (PVar "ls"))) (EMatch (EApp (EApp (EVar "takeBefore") (EVar "cs")) (EVar "l")) (arm (PTuple (PVar "leading") (PVar "rest1")) () (EMatch (EApp (EApp (EApp (EApp (EVar "takeVariantTrailing") (EVar "srcLines")) (EVar "rest1")) (EVar "l")) (EApp (EVar "head") (EVar "ls"))) (arm (PTuple (PVar "trailing") (PVar "rest2")) () (EMatch (EApp (EApp (EApp (EVar "vcommentsFor") (EVar "srcLines")) (EVar "rest2")) (EVar "ls")) (arm (PTuple (PVar "more") (PVar "leftover")) () (ETuple (EBinOp "::" (ETuple (EVar "leading") (EVar "trailing")) (EVar "more")) (EVar "leftover")))))))))
(DTypeSig false "allEmptyPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool")))
(DFunDef false "allEmptyPairs" ((PList)) (EVar "True"))
(DFunDef false "allEmptyPairs" ((PCons (PTuple (PVar "ld") (PVar "tr")) (PVar "xs"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "ld")) (EApp (EVar "isEmptyL") (EVar "tr"))) (EApp (EVar "allEmptyPairs") (EVar "xs"))))
(DTypeSig false "countPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Int")))
(DFunDef false "countPairs" ((PList)) (ELit (LInt 0)))
(DFunDef false "countPairs" ((PCons (PTuple (PVar "ld") (PVar "tr")) (PVar "xs"))) (EBinOp "+" (EBinOp "+" (EApp (EVar "listLen") (EVar "ld")) (EApp (EVar "listLen") (EVar "tr"))) (EApp (EVar "countPairs") (EVar "xs"))))
(DTypeSig false "declDoc" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Decl") (TyTuple (TyCon "String") (TyCon "FmtState"))))))
(DFunDef false "declDoc" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "srcLines") (PAs "d" (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false))) (EMatch (EApp (EApp (EVar "takeNVariantLines") (EVar "vlines")) (EApp (EVar "listLen") (EVar "variants"))) (arm (PTuple (PVar "vlinesRest") (PVar "vls")) () (EMatch (EApp (EApp (EApp (EVar "vcommentsFor") (EVar "srcLines")) (EVar "cs")) (EVar "vls")) (arm (PTuple (PVar "vcomments") (PVar "csRest")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "vcomments")) (EApp (EVar "listLen") (EVar "variants"))) (EApp (EVar "not") (EApp (EVar "allEmptyPairs") (EVar "vcomments")))) (ETuple (EApp (EVar "render") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "printDataDeclCommented") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives")) (EVar "vcomments"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "csRest")) (EVar "vlinesRest")) (EVar "cursor")) (EVar "started")) (EBinOp "+" (EVar "placed") (EApp (EVar "countPairs") (EVar "vcomments"))))) (ETuple (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "cs")) (EVar "vlinesRest")) (EVar "cursor")) (EVar "started")) (EVar "placed")))))))))
(DFunDef false "declDoc" ((PVar "st") PWild (PVar "decl")) (ETuple (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "decl"))) (EVar "st")))
(DTypeSig false "isTrailing" (TyFun (TyCon "Int") (TyFun (TyCon "Comment") (TyCon "Bool"))))
(DFunDef false "isTrailing" ((PVar "endLine") (PVar "c")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")) (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "takeTrailing" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Comment"))))))
(DFunDef false "takeTrailing" ((PVar "cs") (PVar "endLine")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EVar "isTrailing") (EVar "endLine"))) (EVar "cs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isTrailing") (EVar "endLine")) (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "appendTrailing" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "appendTrailing" ((PVar "pieces") (PList)) (EVar "pieces"))
(DFunDef false "appendTrailing" ((PVar "pieces") (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EVar "appendTrailing") (EBinOp "::" (EApp (EVar "commentText") (EVar "c")) (EBinOp "::" (ELit (LString "  ")) (EVar "pieces")))) (EVar "cs")))
(DTypeSig false "isInterior" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Comment") (TyCon "Bool")))))
(DFunDef false "isInterior" ((PVar "startLine") (PVar "endLine") (PVar "c")) (EBlock (DoLet false false (PVar "l") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "l") (EVar "startLine")) (EBinOp "<" (EVar "l") (EVar "endLine"))) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "endLine")) (EApp (EVar "not") (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c")))))))))
(DTypeSig false "isDataDeclF" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isDataDeclF" ((PRec "DData" ((rf "dataOrigin" PWild)) false)) (EVar "True"))
(DFunDef false "isDataDeclF" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "isDataDeclF") (EVar "inner")))
(DFunDef false "isDataDeclF" (PWild) (EVar "False"))
(DTypeSig false "isImportDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImportDecl" ((PCon "DUse" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isImportDecl" (PWild) (EVar "False"))
(DTypeSig false "isSingleNamedFieldData" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isSingleNamedFieldData" ((PRec "DData" ((rf "dataCtors" (PList (PCon "Variant" PWild (PCon "ConNamed" PWild PWild))))) false)) (EVar "True"))
(DFunDef false "isSingleNamedFieldData" (PWild) (EVar "False"))
(DTypeSig false "renderNamedFieldMulti" (TyFun (TyCon "FmtState") (TyFun (TyCon "Decl") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "FmtState"))))))
(DFunDef false "renderNamedFieldMulti" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false) (PVar "derivesOwnLine")) (EMatch (EApp (EApp (EVar "takeNVariantLines") (EVar "vlines")) (ELit (LInt 1))) (arm (PTuple (PVar "vlinesRest") PWild) () (ETuple (EApp (EVar "render") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "printNamedFieldData") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives")) (EVar "derivesOwnLine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "cs")) (EVar "vlinesRest")) (EVar "cursor")) (EVar "started")) (EVar "placed"))))))
(DFunDef false "renderNamedFieldMulti" ((PVar "st") (PVar "decl") PWild) (EApp (EApp (EApp (EVar "declDoc") (EVar "st")) (EApp (EVar "arrayFromList") (EListLit))) (EVar "decl")))
(DTypeSig false "commentAfterFields" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "Bool"))))))
(DFunDef false "commentAfterFields" ((PVar "srcLines") (PVar "headerLine") (PVar "decl") (PVar "interior")) (EBlock (DoLet false false (PVar "nFields") (EApp (EVar "namedFieldCount") (EVar "decl"))) (DoExpr (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "classifiedIdx") (EVar "t")) (EVar "nFields")))) (EApp (EApp (EApp (EApp (EVar "classifyIdxs") (EVar "headerLine")) (EVar "srcLines")) (ELit (LInt 0))) (EVar "interior")))))))
(DTypeSig false "classifiedIdx" (TyFun (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind")) (TyCon "Int")))
(DFunDef false "classifiedIdx" ((PTuple PWild (PVar "idx") PWild)) (EVar "idx"))
(DTypeSig false "namedFieldCount" (TyFun (TyCon "Decl") (TyCon "Int")))
(DFunDef false "namedFieldCount" ((PRec "DData" ((rf "dataCtors" (PList (PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))))) false)) (EApp (EVar "listLen") (EVar "fields")))
(DFunDef false "namedFieldCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "spliceInterior" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Comment"))))))))
(DFunDef false "spliceInterior" ((PVar "srcLines") (PVar "declStr") (PVar "startLine") (PVar "interior")) (EBlock (DoLet false false (PVar "outLines") (EApp (EVar "splitNl") (EVar "declStr"))) (DoLet false false (PVar "classified") (EApp (EApp (EApp (EApp (EVar "classifyIdxs") (EVar "startLine")) (EVar "srcLines")) (ELit (LInt 0))) (EVar "interior"))) (DoLet false false (PVar "groups") (EApp (EVar "groupRuns") (EVar "classified"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "attachInterior") (EVar "outLines")) (EVar "groups")) (ELit (LInt 0))) (arm (PTuple (PVar "newLines") (PVar "consumed")) () (ETuple (EApp (EVar "joinNl") (EVar "newLines")) (EVar "consumed")))))))
(DTypeSig false "nthLine" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "nthLine" ((PVar "srcLines") (PVar "n")) (EBlock (DoLet false false (PVar "i") (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 1))) (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "srcLines"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "srcLines")) (ELit (LString ""))))))
(DTypeSig false "isStandaloneSrc" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "Bool"))))
(DFunDef false "isStandaloneSrc" ((PVar "srcLines") (PVar "c")) (EBinOp "==" (EApp (EVar "commentCol") (EVar "c")) (EApp (EVar "leadingSpaceCount") (EApp (EApp (EVar "nthLine") (EVar "srcLines")) (EApp (EVar "commentLine") (EVar "c"))))))
(DData Private "CKind" () ((variant "CTrailing" (ConPos)) (variant "CStandalone" (ConPos))) ())
(DTypeSig false "classifyKind" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "CKind"))))
(DFunDef false "classifyKind" ((PVar "srcLines") (PVar "c")) (EIf (EApp (EApp (EVar "isStandaloneSrc") (EVar "srcLines")) (EVar "c")) (EVar "CStandalone") (EVar "CTrailing")))
(DTypeSig false "classifyIdxs" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))))))))
(DFunDef false "classifyIdxs" ((PVar "startLine") (PVar "srcLines") (PVar "eaten0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "eaten") (PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "classifyKind") (EVar "srcLines")) (EVar "c"))) (DoLet false false (PVar "idx") (EBinOp "-" (EBinOp "-" (EApp (EVar "commentLine") (EVar "c")) (EVar "startLine")) (EVar "eaten"))) (DoLet false false (PVar "eaten1") (EMatch (EVar "k") (arm (PCon "CStandalone") () (EBinOp "+" (EVar "eaten") (ELit (LInt 1)))) (arm (PCon "CTrailing") () (EVar "eaten")))) (DoExpr (EBinOp "::" (ETuple (EVar "c") (EVar "idx") (EVar "k")) (EApp (EApp (EVar "go") (EVar "eaten1")) (EVar "cs")))))))) (EApp (EApp (EVar "go") (EVar "eaten0")) (EVar "xs0"))))
(DTypeSig false "groupRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind")))))))
(DFunDef false "groupRuns" ((PList)) (EListLit))
(DFunDef false "groupRuns" ((PCons (PTuple (PVar "c") (PVar "i") (PVar "k")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "spanSameIdx") (EVar "i")) (EVar "rest")) (arm (PTuple (PVar "same") (PVar "rest2")) () (EBinOp "::" (ETuple (EVar "i") (EBinOp "::" (ETuple (EVar "c") (EVar "k")) (EApp (EApp (EMethodRef "map") (EVar "dropIdx")) (EVar "same")))) (EApp (EVar "groupRuns") (EVar "rest2"))))))
(DTypeSig false "dropIdx" (TyFun (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind")) (TyTuple (TyCon "Comment") (TyCon "CKind"))))
(DFunDef false "dropIdx" ((PTuple (PVar "c") PWild (PVar "k"))) (ETuple (EVar "c") (EVar "k")))
(DTypeSig false "spanSameIdx" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind"))) (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "Int") (TyCon "CKind")))))))
(DFunDef false "spanSameIdx" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanSameIdx" ((PVar "i") (PCons (PTuple (PVar "c") (PVar "j") (PVar "k")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "j")) (EMatch (EApp (EApp (EVar "spanSameIdx") (EVar "i")) (EVar "rest")) (arm (PTuple (PVar "same") (PVar "rest2")) () (ETuple (EBinOp "::" (ETuple (EVar "c") (EVar "j") (EVar "k")) (EVar "same")) (EVar "rest2")))) (ETuple (EListLit) (EBinOp "::" (ETuple (EVar "c") (EVar "j") (EVar "k")) (EVar "rest")))))
(DTypeSig false "attachInterior" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Comment")))))))
(DFunDef false "attachInterior" ((PList) PWild PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "attachInterior" ((PCons (PVar "ln") (PVar "rest")) (PVar "groups") (PVar "idx")) (EMatch (EApp (EApp (EVar "takeGroupFor") (EVar "idx")) (EVar "groups")) (arm (PTuple (PVar "mine") (PVar "groupsRest")) () (EMatch (EApp (EApp (EApp (EVar "attachInterior") (EVar "rest")) (EVar "groupsRest")) (EBinOp "+" (EVar "idx") (ELit (LInt 1)))) (arm (PTuple (PVar "restLines") (PVar "consumed1")) () (EMatch (EVar "mine") (arm (PList) () (ETuple (EBinOp "::" (EVar "ln") (EVar "restLines")) (EVar "consumed1"))) (arm PWild () (EBlock (DoLet false false (PVar "standalone") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "isStandaloneP") (EVar "p")))) (EVar "mine"))) (DoLet false false (PVar "trailing") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isStandaloneP") (EVar "p"))))) (EVar "mine"))) (DoLet false false (PVar "ln1") (EApp (EApp (EVar "appendTrailingP") (EVar "ln")) (EVar "trailing"))) (DoLet false false (PVar "above") (EApp (EApp (EVar "standaloneLinesFor") (EVar "ln")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "standalone")))) (DoExpr (ETuple (EBinOp "++" (EVar "above") (EBinOp "::" (EVar "ln1") (EVar "restLines"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mine")) (EVar "consumed1"))))))))))))
(DTypeSig false "isStandaloneP" (TyFun (TyTuple (TyCon "Comment") (TyCon "CKind")) (TyCon "Bool")))
(DFunDef false "isStandaloneP" ((PTuple PWild (PCon "CStandalone"))) (EVar "True"))
(DFunDef false "isStandaloneP" ((PTuple PWild (PCon "CTrailing"))) (EVar "False"))
(DTypeSig false "appendTrailingP" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))) (TyCon "String"))))
(DFunDef false "appendTrailingP" ((PVar "ln") (PList)) (EVar "ln"))
(DFunDef false "appendTrailingP" ((PVar "ln") (PCons (PTuple (PVar "c") PWild) (PVar "rest"))) (EApp (EApp (EVar "appendTrailingP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ln"))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EApp (EVar "commentText") (EVar "c")))) (ELit (LString "")))) (EVar "rest")))
(DTypeSig false "takeGroupFor" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Comment") (TyCon "CKind")))))))))
(DFunDef false "takeGroupFor" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "takeGroupFor" ((PVar "idx") (PCons (PTuple (PVar "i") (PVar "cs")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "idx")) (ETuple (EVar "cs") (EVar "rest")) (ETuple (EListLit) (EBinOp "::" (ETuple (EVar "i") (EVar "cs")) (EVar "rest")))))
(DTypeSig false "standaloneLinesFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "standaloneLinesFor" ((PVar "ln") (PVar "cs")) (EBlock (DoLet false false (PVar "ind") (EApp (EVar "leadingSpaces") (EVar "ln"))) (DoLet false false (PVar "inside") (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EVar "trimLeft") (EVar "ln"))) (ELit (LString "}"))) (ELit (LString "  ")) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EVar "ind") (EVar "inside")) (EApp (EVar "commentText") (EVar "c"))))) (EVar "cs")))))
(DTypeSig false "leadingSpaceCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "leadingSpaceCount" ((PVar "s")) (EApp (EApp (EApp (EVar "leadingSpaceCountGo") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "s"))))
(DTypeSig false "leadingSpaceCountGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leadingSpaceCountGo" ((PVar "src") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "leadingSpaces" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "leadingSpaces" ((PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "leadingSpaceCount") (EVar "s"))) (EVar "s")))
(DTypeSig false "dropConsumed" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Comment")))))
(DFunDef false "dropConsumed" ((PVar "cs") (PVar "consumed")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "anyLineEq") (EApp (EVar "commentLine") (EVar "c"))) (EVar "consumed"))))) (EVar "cs")))
(DTypeSig false "anyLineEq" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "Bool"))))
(DFunDef false "anyLineEq" (PWild (PList)) (EVar "False"))
(DFunDef false "anyLineEq" ((PVar "l") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "l")) (EVar "True") (EApp (EApp (EVar "anyLineEq") (EVar "l")) (EVar "cs"))))
(DTypeSig false "verbatimSpan" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "verbatimSpan" ((PVar "srcLines") (PVar "startLine") (PVar "endLine")) (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "spanLines") (EVar "srcLines")) (EVar "startLine")) (EVar "endLine"))))
(DTypeSig false "spanLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spanLines" ((PVar "srcLines") (PVar "startLine") (PVar "endLine")) (EApp (EApp (EApp (EApp (EVar "spanGo") (EVar "srcLines")) (EApp (EApp (EMethodRef "min") (EApp (EVar "arrayLength") (EVar "srcLines"))) (EVar "endLine"))) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "startLine"))) (EListLit)))
(DTypeSig false "spanGo" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "spanGo" ((PVar "srcLines") (PVar "idx0") (PVar "lo") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "idx") (PVar "acc")) (EIf (EBinOp "<" (EVar "idx") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "idx") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "idx") (ELit (LInt 1)))) (EVar "srcLines")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "idx0")) (EVar "acc0"))))
(DTypeSig false "splitByEndLine" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Comment"))))))
(DFunDef false "splitByEndLine" ((PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitByEndLine" ((PCons (PVar "c") (PVar "rest")) (PVar "endLine")) (EIf (EBinOp ">" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")) (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EMatch (EApp (EApp (EVar "splitByEndLine") (EVar "rest")) (EApp (EApp (EMethodRef "max") (EVar "endLine")) (EApp (EVar "commentEndLine") (EVar "c")))) (arm (PTuple (PVar "mine") (PVar "after")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "after"))))))
(DTypeSig false "commentEndLine" (TyFun (TyCon "Comment") (TyCon "Int")))
(DFunDef false "commentEndLine" ((PVar "c")) (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "countNl") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "appendAfterComments" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "FmtState"))))
(DFunDef false "appendAfterComments" ((PCon "FmtState" (PVar "p") (PVar "c") (PVar "v") (PVar "cur") (PVar "s") (PVar "pl")) (PVar "after")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "p")) (EBinOp "++" (EVar "c") (EVar "after"))) (EVar "v")) (EVar "cur")) (EVar "s")) (EVar "pl")))
(DTypeSig false "toPComment" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "PComment"))))
(DFunDef false "toPComment" ((PVar "srcLines") (PVar "c")) (EApp (EApp (EApp (EApp (EVar "PComment") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EVar "commentCol") (EVar "c"))) (EApp (EVar "commentText") (EVar "c"))) (EApp (EApp (EVar "isStandaloneSrc") (EVar "srcLines")) (EVar "c"))))
(DTypeSig false "anyCommaWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Bool")))))
(DFunDef false "anyCommaWithin" ((PVar "lo") (PVar "hi") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "l") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "l") (EVar "lo")) (EBinOp "<=" (EVar "l") (EVar "hi"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "stepDecl" (TyFun (TyCon "FmtState") (TyFun (TyCon "FmtInput") (TyFun (TyCon "Subject") (TyFun (TyCon "DeclPos") (TyCon "FmtState"))))))
(DFunDef false "stepDecl" ((PVar "st") (PVar "input") (PVar "subject") (PVar "dp")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "declPosLine") (EVar "dp"))) (DoLet false false (PVar "endLine") (EApp (EVar "declPosEndLine") (EVar "dp"))) (DoLet false false (PVar "st1") (EApp (EApp (EVar "flushBefore") (EVar "st")) (EVar "line"))) (DoExpr (EMatch (EVar "st1") (arm (PCon "FmtState" (PVar "pieces1") (PVar "cs1") (PVar "vlines1") (PVar "cursor1") (PVar "started1") (PVar "placed1")) () (EMatch (EApp (EApp (EVar "splitByEndLine") (EVar "cs1")) (EVar "endLine")) (arm (PTuple (PVar "mine") (PVar "after")) () (EBlock (DoLet false false (PVar "stSpan") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces1")) (EVar "mine")) (EVar "vlines1")) (EVar "cursor1")) (EVar "started1")) (EVar "placed1"))) (DoLet false false (PVar "stOut") (EApp (EApp (EApp (EApp (EApp (EVar "stepDeclSpan") (EVar "stSpan")) (EVar "input")) (EVar "subject")) (EVar "line")) (EVar "endLine"))) (DoExpr (EApp (EApp (EVar "appendAfterComments") (EVar "stOut")) (EVar "after")))))))))))
(DTypeSig false "stepDeclSpan" (TyFun (TyCon "FmtState") (TyFun (TyCon "FmtInput") (TyFun (TyCon "Subject") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState")))))))
(DFunDef false "stepDeclSpan" ((PCon "FmtState" (PVar "pieces0") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "input") (PCon "Subject" (PVar "decl") (PVar "changedFrom")) (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EApp (EApp (EVar "blankLineIfNeeded") (EVar "pieces0")) (EVar "line")) (EVar "cursor")) (EVar "started"))) (DoLet false false (PVar "st") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EListLit)) (EVar "cs")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (DoLet false true (PVar "print") (ELam ((PVar "d")) (EIf (EApp (EVar "isDataDeclF") (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "stepAttributedData") (EVar "st")) (EFieldAccess (EVar "input") "srcLines")) (EVar "d")) (EVar "line")) (EVar "endLine")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stepExprDecl") (EVar "st")) (EFieldAccess (EVar "input") "srcLines")) (EFieldAccess (EVar "input") "commas")) (EVar "d")) (EVar "line")) (EVar "endLine"))))) (DoLet false false (PCon "FmtState" (PVar "own") (PVar "csRest") (PVar "vlinesRest") (PVar "cursor2") (PVar "started2") (PVar "placed2")) (EApp (EDictApp "print") (EVar "decl"))) (DoLet false false (PVar "commented") (EMatch (EVar "changedFrom") (arm (PCon "Some" (PVar "original")) ((GBool (EApp (EVar "isNonEmptyL") (EVar "cs")))) (EApp (EVar "fmtPieces") (EApp (EDictApp "print") (EVar "original")))) (arm PWild () (EVar "own")))) (DoLet false false (PVar "source") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verbatimDecl") (EFieldAccess (EVar "input") "srcLines")) (EVar "pieces0")) (EVar "cursor")) (EVar "line")) (EVar "endLine")) (EVar "cs"))) (DoLet false false (PVar "faithful") (EBinOp "&&" (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "cs")) (EApp (EApp (EVar "commentsKept") (EVar "source")) (EApp (EVar "printedText") (EVar "commented")))) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "input") "readBack")) (EApp (EApp (EVar "sameProgram") (EListLit (EVar "decl"))) (EApp (EVar "printedText") (EVar "own")))))) (DoExpr (EIf (EVar "faithful") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "++" (EVar "own") (EVar "pieces"))) (EVar "csRest")) (EVar "vlinesRest")) (EVar "cursor2")) (EVar "started2")) (EVar "placed2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EVar "source") (EVar "pieces")))) (EListLit)) (EVar "vlinesRest")) (EApp (EApp (EMethodRef "max") (EVar "endLine")) (EApp (EVar "lastCommentLine") (EVar "cs")))) (EVar "True")) (EBinOp "+" (EVar "placed") (EApp (EVar "listLen") (EVar "cs"))))))))
(DTypeSig false "printedText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "printedText" ((PVar "pieces")) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EVar "pieces"))))
(DTypeSig false "lastCommentLine" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "Int")))
(DFunDef false "lastCommentLine" ((PVar "cs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "l") (PVar "c")) (EApp (EApp (EMethodRef "max") (EVar "l")) (EApp (EVar "commentEndLine") (EVar "c"))))) (ELit (LInt 0))) (EVar "cs")))
(DTypeSig false "verbatimDecl" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "String"))))))))
(DFunDef false "verbatimDecl" ((PVar "srcLines") (PVar "pieces") (PVar "cursor") (PVar "line") (PVar "endLine") (PVar "cs")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "verbatimSpan") (EVar "srcLines")) (EVar "line")) (EApp (EApp (EMethodRef "max") (EVar "endLine")) (EApp (EVar "lastCommentLine") (EVar "cs"))))) (DoExpr (EMatch (EVar "pieces") (arm (PCons PWild (PCons (PVar "comment") PWild)) ((GBool (EBinOp "==" (EVar "cursor") (EVar "line")))) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EVar "splitNl") (EVar "comment"))))) (DoExpr (EApp (EVar "trimLeft") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "shared"))) (EApp (EVar "stringLength") (EVar "whole"))) (EVar "whole")))))) (arm PWild () (EVar "whole"))))))
(DTypeSig false "stepExprDecl" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState"))))))))
(DFunDef false "stepExprDecl" ((PCon "FmtState" (PVar "pieces2") (PVar "cs1") (PVar "vlines1") (PVar "_cursor1") (PVar "_started1") (PVar "placed1")) (PVar "srcLines") (PVar "commas") (PVar "decl") (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "interior") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs1"))) (DoExpr (EApp (EApp (EVar "setComments") (EApp (EApp (EMethodRef "map") (EApp (EVar "toPComment") (EVar "srcLines"))) (EVar "interior"))) (EBinOp "+" (EVar "endLine") (ELit (LInt 1))))) (DoExpr (EApp (EVar "setImportForced") (EBinOp "&&" (EApp (EVar "isImportDecl") (EVar "decl")) (EApp (EApp (EApp (EVar "anyCommaWithin") (EVar "line")) (EVar "endLine")) (EVar "commas"))))) (DoLet false false (PVar "declStr0") (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "decl")))) (DoLet false false (PVar "leftover") (EApp (EVar "takeLeftoverComments") (ELit LUnit))) (DoLet false false (PVar "placedNow") (EApp (EVar "commentsPlaced") (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "leftover")) (EBlock (DoLet false false (PVar "inSpan") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "<=" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")))) (EVar "cs1"))) (DoLet false false (PVar "csRest") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp ">" (EApp (EVar "commentLine") (EVar "c")) (EVar "endLine")))) (EVar "cs1"))) (DoLet false false (PVar "pieces3") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EApp (EApp (EVar "verbatimSpan") (EVar "srcLines")) (EVar "line")) (EVar "endLine")) (EVar "pieces2")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces3")) (EVar "csRest")) (EVar "vlines1")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EVar "placed1") (EApp (EVar "listLen") (EVar "inSpan")))))) (EBlock (DoLet false false (PVar "cs3") (EApp (EApp (EVar "dropConsumed") (EVar "cs1")) (EVar "interior"))) (DoExpr (EMatch (EApp (EApp (EVar "takeTrailing") (EVar "cs3")) (EVar "endLine")) (arm (PTuple (PVar "trailing") (PVar "csRest")) () (EBlock (DoLet false false (PVar "pieces4") (EApp (EApp (EVar "appendTrailing") (EBinOp "::" (EVar "declStr0") (EVar "pieces2"))) (EVar "trailing"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EVar "pieces4"))) (EVar "csRest")) (EVar "vlines1")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EBinOp "+" (EVar "placed1") (EVar "placedNow")) (EApp (EVar "listLen") (EVar "trailing"))))))))))))))
(DTypeSig false "stepAttributedData" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState")))))))
(DFunDef false "stepAttributedData" ((PVar "st") (PVar "srcLines") (PAs "d" (PRec "DData" () false)) (PVar "line") (PVar "endLine")) (EApp (EApp (EApp (EApp (EApp (EVar "stepDataDecl") (EVar "st")) (EVar "srcLines")) (EVar "d")) (EVar "line")) (EVar "endLine")))
(DFunDef false "stepAttributedData" ((PCon "FmtState" (PVar "pieces") (PVar "cs") (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed")) (PVar "srcLines") (PVar "decl") (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "bareDecl") (EVar "decl"))) (DoLet false false (PVar "nameLine") (EMatch (EApp (EVar "declNameLoc") (EVar "bare")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "l") PWild PWild PWild)) () (EVar "l")) (arm (PCon "None") () (EVar "line")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "nameLine")))) (EVar "cs")) (EBlock (DoLet false false (PTuple (PVar "vlinesRest") PWild) (EApp (EApp (EVar "takeNVariantLines") (EVar "vlines")) (EApp (EVar "variantCount") (EVar "bare")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EApp (EApp (EVar "verbatimSpan") (EVar "srcLines")) (EVar "line")) (EVar "endLine")) (EVar "pieces")))) (EListLit)) (EVar "vlinesRest")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EVar "placed") (EApp (EVar "listLen") (EVar "cs")))))) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "decl")))) (DoLet false false (PVar "attrsLength") (EBinOp "-" (EApp (EVar "stringLength") (EVar "whole")) (EApp (EVar "stringLength") (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "bare")))))) (DoLet false false (PVar "attrs") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "attrsLength")) (EVar "whole"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "stepDataDecl") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (EVar "attrs") (EVar "pieces"))) (EVar "cs")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (EVar "srcLines")) (EVar "bare")) (EVar "nameLine")) (EVar "endLine"))))))))
(DTypeSig false "variantCount" (TyFun (TyCon "Decl") (TyCon "Int")))
(DFunDef false "variantCount" ((PRec "DData" ((rf "dataCtors" None)) false)) (EApp (EVar "listLen") (EVar "dataCtors")))
(DFunDef false "variantCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "stepDataDecl" (TyFun (TyCon "FmtState") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "FmtState")))))))
(DFunDef false "stepDataDecl" ((PCon "FmtState" (PVar "pieces2") (PVar "cs1") (PVar "vlines1") (PVar "cursor1") (PVar "started1") (PVar "placed1")) (PVar "srcLines") (PVar "decl") (PVar "line") (PVar "endLine")) (EBlock (DoLet false false (PVar "variantLine") (EMatch (EVar "vlines1") (arm (PCons (PVar "vl") PWild) () (EVar "vl")) (arm (PList) () (EVar "line")))) (DoLet false false (PVar "fieldComments") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "commentLine") (EVar "c")) (EVar "variantLine")))) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isStrictInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs1")))) (DoLet false false (PVar "nfMulti") (EBinOp "&&" (EApp (EVar "isSingleNamedFieldData") (EVar "decl")) (EApp (EVar "isNonEmptyL") (EVar "fieldComments")))) (DoLet false false (PVar "headerLine") (EIf (EVar "nfMulti") (EVar "variantLine") (EVar "line"))) (DoLet false false (PVar "strictInterior") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isStrictInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs1"))) (DoLet false false (PVar "derivesOwnLine") (EBinOp "&&" (EVar "nfMulti") (EApp (EApp (EApp (EApp (EVar "commentAfterFields") (EVar "srcLines")) (EVar "headerLine")) (EVar "decl")) (EVar "strictInterior")))) (DoExpr (EMatch (EApp (EApp (EVar "takeTrailing") (EVar "cs1")) (EVar "endLine")) (arm (PTuple (PVar "trailing") (PVar "csNoTrail")) () (EBlock (DoLet false false (PVar "st2") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces2")) (EVar "csNoTrail")) (EVar "vlines1")) (EVar "cursor1")) (EVar "started1")) (EVar "placed1"))) (DoLet false false (PVar "rendered") (EIf (EVar "nfMulti") (EApp (EApp (EApp (EVar "renderNamedFieldMulti") (EVar "st2")) (EVar "decl")) (EVar "derivesOwnLine")) (EApp (EApp (EApp (EVar "declDoc") (EVar "st2")) (EVar "srcLines")) (EVar "decl")))) (DoExpr (EMatch (EVar "rendered") (arm (PTuple (PVar "declStr0") (PCon "FmtState" (PVar "pieces3") (PVar "cs3") (PVar "vlines3") (PVar "_cursor3") (PVar "_started3") (PVar "placed3"))) () (EBlock (DoLet false false (PVar "interior") (EIf (EVar "nfMulti") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "isStrictInterior") (EVar "line")) (EVar "endLine"))) (EVar "cs3")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "spliceInterior") (EVar "srcLines")) (EVar "declStr0")) (EVar "headerLine")) (EVar "interior")) (arm (PTuple (PVar "declStr") (PVar "consumed")) () (EBlock (DoLet false false (PVar "cs3b") (EApp (EApp (EVar "dropConsumed") (EVar "cs3")) (EVar "consumed"))) (DoLet false false (PVar "pieces4") (EApp (EApp (EVar "appendTrailing") (EBinOp "::" (EVar "declStr") (EVar "pieces3"))) (EVar "trailing"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EBinOp "::" (ELit (LString "\n")) (EVar "pieces4"))) (EVar "cs3b")) (EVar "vlines3")) (EVar "endLine")) (EVar "True")) (EBinOp "+" (EBinOp "+" (EVar "placed3") (EApp (EVar "listLen") (EVar "consumed"))) (EApp (EVar "listLen") (EVar "trailing")))))))))))))))))))
(DTypeSig false "isStrictInterior" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Comment") (TyCon "Bool")))))
(DFunDef false "isStrictInterior" ((PVar "startLine") (PVar "endLine") (PVar "c")) (EBlock (DoLet false false (PVar "l") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "l") (EVar "startLine")) (EBinOp "<" (EVar "l") (EVar "endLine"))) (EApp (EVar "isSingleLine") (EApp (EVar "commentText") (EVar "c")))))))
(DTypeSig false "walkDecls" (TyFun (TyCon "FmtState") (TyFun (TyCon "FmtInput") (TyFun (TyApp (TyCon "List") (TyCon "Subject")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyCon "FmtState"))))))
(DFunDef false "walkDecls" ((PVar "st0") (PVar "input") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PVar "st") (PList) PWild) (EVar "st")) (clause ((PVar "st") PWild (PList)) (EVar "st")) (clause ((PVar "st") (PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "stepDecl") (EVar "st")) (EVar "input")) (EVar "d")) (EVar "p"))) (EVar "ds")) (EVar "ps"))))) (EApp (EApp (EApp (EVar "go") (EVar "st0")) (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "formatSubjects" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Subject")) (TyFun (TyCon "ParsedSource") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "formatSubjects" ((PVar "readBack") (PVar "subjects") (PVar "parsed") (PVar "src")) (EBlock (DoLet false false (PVar "positions") (EApp (EVar "parsedPositions") (EVar "parsed"))) (DoLet false false (PVar "commas") (EApp (EVar "metadataTrailingCommas") (EApp (EVar "parsedMetadata") (EVar "parsed")))) (DoLet false false (PVar "comments") (EApp (EVar "collectComments") (EVar "src"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "positionsDecls") (EVar "positions"))) (EApp (EVar "listLen") (EVar "subjects"))) (EApp (EVar "panic") (ELit (LString "medaka fmt: internal error — declaration positions do not line up with the declarations; refusing to format"))) (EBlock (DoExpr (EApp (EVar "setTrailingCommas") (EVar "commas"))) (DoExpr (EApp (EVar "setUnitStarts") (EApp (EVar "metadataUnitStarts") (EApp (EVar "parsedMetadata") (EVar "parsed"))))) (DoLet false false (PVar "st0") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EListLit)) (EVar "comments")) (EApp (EVar "positionsVariantLines") (EVar "positions"))) (ELit (LInt 0))) (EVar "False")) (ELit (LInt 0)))) (DoLet false false (PVar "input") (ERecordCreate "FmtInput" ((fa "srcLines" (EApp (EVar "arrayFromList") (EApp (EVar "splitNl") (EVar "src")))) (fa "commas" (EVar "commas")) (fa "readBack" (EVar "readBack"))))) (DoLet false false (PVar "walked") (EApp (EApp (EApp (EApp (EVar "walkDecls") (EVar "st0")) (EVar "input")) (EVar "subjects")) (EApp (EVar "positionsDecls") (EVar "positions")))) (DoLet false false (PCon "FmtState" (PVar "pieces") PWild PWild PWild PWild (PVar "placed")) (EApp (EVar "drainAll") (EVar "walked"))) (DoExpr (EApp (EApp (EVar "checkCommentCount") (EApp (EVar "listLen") (EVar "comments"))) (EVar "placed"))) (DoExpr (EApp (EApp (EVar "restoreVerbatimLiterals") (EVar "src")) (EApp (EVar "printedText") (EVar "pieces")))))))))
(DTypeSig false "checkCommentCount" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "checkCommentCount" ((PVar "total") (PVar "placed")) (EIf (EBinOp "/=" (EVar "total") (EVar "placed")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fmt: internal error — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " comments in, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placed")))) (ELit (LString " placed; refusing to write output that would lose a comment")))) (ELit LUnit)))
(DTypeSig false "drainAll" (TyFun (TyCon "FmtState") (TyCon "FmtState")))
(DFunDef false "drainAll" ((PCon "FmtState" (PVar "pieces") (PList) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EListLit)) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed")))
(DFunDef false "drainAll" ((PCon "FmtState" (PVar "pieces") (PCons (PVar "c") (PVar "rest")) (PVar "vlines") (PVar "cursor") (PVar "started") (PVar "placed"))) (EApp (EVar "drainAll") (EApp (EApp (EVar "emitComment") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FmtState") (EVar "pieces")) (EVar "rest")) (EVar "vlines")) (EVar "cursor")) (EVar "started")) (EVar "placed"))) (EVar "c"))))
(DTypeSig true "formatSource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "formatSource" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EApp (EVar "formatSourcePairs") (EVar "src")) (EVar "toks")) (EVar "pairs")))))
(DTypeSig true "formatSourcePairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "String")))))
(DFunDef false "formatSourcePairs" ((PVar "src") (PVar "toks") (PVar "pairs")) (EMatch (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Some" (PVar "parsed")) () (EApp (EApp (EVar "formatParsed") (EVar "src")) (EVar "parsed"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "parse error"))))))
(DTypeSig true "formatParsed" (TyFun (TyCon "String") (TyFun (TyCon "ParsedSource") (TyCon "String"))))
(DFunDef false "formatParsed" ((PVar "src0") (PVar "parsed0")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PVar "src") (PVar "parsed")) (EBlock (DoLet false false (PVar "formatted") (EApp (EApp (EVar "formatOnce") (EVar "src")) (EVar "parsed"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EVar "formatted") (EVar "src"))) (EVar "formatted") (EBlock (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "formatted")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "again")) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "formatted")) (EVar "again")))) (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "formatted")) (EVar "toks")) (EVar "pairs")))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "passLimit")) (EVar "src0")) (EVar "parsed0"))))
(DTypeSig false "passLimit" (TyCon "Int"))
(DFunDef false "passLimit" () (ELit (LInt 4)))
(DTypeSig false "formatOnce" (TyFun (TyCon "String") (TyFun (TyCon "ParsedSource") (TyCon "String"))))
(DFunDef false "formatOnce" ((PVar "src") (PVar "parsed")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "parsedDecls") (EVar "parsed"))) (DoLet false false (PVar "subjects") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "Subject") (EVar "d")) (EVar "None")))) (EVar "decls"))) (DoLet false false (PVar "formatted") (EApp (EApp (EApp (EApp (EVar "formatSubjects") (EVar "False")) (EVar "subjects")) (EVar "parsed")) (EVar "src"))) (DoExpr (EIf (EApp (EApp (EVar "sameProgram") (EVar "decls")) (EVar "formatted")) (EVar "formatted") (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EApp (EApp (EVar "formatSubjects") (EVar "True")) (EVar "subjects")) (EVar "parsed")) (EVar "src"))) (DoExpr (EIf (EApp (EApp (EVar "sameProgram") (EVar "decls")) (EVar "checked")) (EVar "checked") (EApp (EVar "panic") (ELit (LString "medaka fmt: internal error — the formatted text is not the program that was read; refusing to produce it"))))))))))
(DTypeSig true "formatRewritten" (TyFun (TyCon "String") (TyFun (TyCon "ParsedSource") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "String"))))))
(DFunDef false "formatRewritten" ((PVar "src") (PVar "parsed") (PVar "rewritten")) (EBlock (DoLet false true (PVar "subject") (ELam ((PVar "original")) (ELam ((PTuple (PVar "now") (PVar "changed"))) (EApp (EApp (EVar "Subject") (EVar "now")) (EIf (EVar "changed") (EApp (EVar "Some") (EVar "original")) (EVar "None")))))) (DoLet false false (PVar "subjects") (EApp (EApp (EApp (EVar "zipWith") (EVar "subject")) (EApp (EVar "parsedDecls") (EVar "parsed"))) (EVar "rewritten"))) (DoLet false false (PVar "formatted") (EApp (EApp (EApp (EApp (EVar "formatSubjects") (EVar "True")) (EVar "subjects")) (EVar "parsed")) (EVar "src"))) (DoLet false false (PVar "now") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "rewritten"))) (DoExpr (EIf (EApp (EApp (EVar "sameProgram") (EVar "now")) (EVar "formatted")) (EApp (EVar "Ok") (EVar "formatted")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EMethodRef "map") (EVar "declPosLine")) (EApp (EVar "positionsDecls") (EApp (EVar "parsedPositions") (EVar "parsed"))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "firstChanged") (EVar "now")) (EVar "formatted")) (EVar "lines")))))))))
(DTypeSig false "firstChanged" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "firstChanged" ((PVar "decls") (PVar "text") (PVar "lines")) (EBlock (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoLet false false (PVar "again") (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "text")) (EVar "toks")) (EVar "pairs")))) (DoLet false false (PVar "same") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "sameDecl") (EVar "a")) (EVar "b")))) (EVar "decls")) (EVar "again"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "head") (EVar "lines")))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "first")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "kept") PWild)) (EApp (EVar "not") (EVar "kept")))) (EApp (EApp (EVar "zip") (EVar "same")) (EVar "lines"))))))))
(DTypeSig true "formatSourceChecked" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "String"))))))
(DFunDef false "formatSourceChecked" ((PVar "src") (PVar "toks") (PVar "pairs")) (EMatch (EApp (EApp (EApp (EVar "prescanErrorPairs") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Some" (PVar "parsed")) () (EApp (EVar "Ok") (EApp (EApp (EVar "formatParsed") (EVar "src")) (EVar "parsed")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EApp (EVar "formatSourcePairs") (EVar "src")) (EVar "toks")) (EVar "pairs")))) (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "src")) (EVar "toks")) (EVar "pairs"))))))))
(DTypeSig true "formattedParseFault" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formattedParseFault" ((PVar "formatted")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "formatted")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EVar "parseErrorMessage") (EVar "e")))) (arm (PCon "Ok" PWild) () (EVar "None"))))))
(DTypeSig false "isTripleStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isTripleStringAt" ((PVar "src") (PVar "pos")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3)))) (EVar "src")) (ELit (LString "\"\"\""))))
(DTypeSig false "isRawStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isRawStringAt" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "opening") (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "src"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "opening") (ELit (LString "r\""))) (EBinOp "==" (EVar "opening") (ELit (LString "r#")))))))
(DTypeSig false "stringLitSpans" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "stringLitSpans" ((PList) PWild) (EListLit))
(DFunDef false "stringLitSpans" (PWild (PList)) (EListLit))
(DFunDef false "stringLitSpans" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EMatch (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) () (EBinOp "::" (ETuple (EVar "s") (EVar "end")) (EBinOp "++" (EVar "inner") (EApp (EApp (EVar "stringLitSpans") (EVar "ts2")) (EVar "ps2")))))))
(DFunDef false "stringLitSpans" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps")))
(DTypeSig false "interpLitBody" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "interpLitBody" ((PList) PWild) (EVar "None"))
(DFunDef false "interpLitBody" (PWild (PList)) (EVar "None"))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpEnd" PWild) (PVar "ts")) (PCons (PTuple PWild (PVar "e")) (PVar "ps"))) (EApp (EVar "Some") (ETuple (EVar "e") (EListLit) (EVar "ts") (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "nend") (PVar "nested") (PVar "ts2") (PVar "ps2")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts3") (PVar "ps3"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "nend")) (EBinOp "++" (EVar "nested") (EVar "inner"))) (EVar "ts3") (EVar "ps3")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts2")) (EVar "ps2"))))))))
(DFunDef false "interpLitBody" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")))
(DTypeSig false "verbatimLitInfo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "verbatimLitInfo" (PWild (PList)) (EListLit))
(DFunDef false "verbatimLitInfo" ((PVar "src") (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ls"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSlice") (EVar "s")) (EVar "e")) (EVar "src"))) (DoLet false false (PVar "keep") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isTripleStringAt") (EVar "src")) (EVar "s")) (EApp (EApp (EVar "isRawStringAt") (EVar "src")) (EVar "s"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "text"))) (EApp (EVar "not") (EApp (EVar "holdsHidden") (EVar "text")))))) (DoExpr (EBinOp "::" (ETuple (EVar "keep") (EIf (EVar "keep") (EVar "text") (ELit (LString "")))) (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EVar "ls"))))))
(DTypeSig false "holdsHidden" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsHidden" ((PVar "text")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "hiddenInSource") (EApp (EVar "charCode") (EVar "c"))))) (EApp (EVar "stringToChars") (EVar "text"))))
(DTypeSig false "tripleStringSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "True") (PVar "raw")) (PVar "is")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ss"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e") (EVar "raw")) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss"))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "False") PWild) (PVar "is")) (PCons PWild (PVar "ss"))) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss")))
(DFunDef false "tripleStringSubs" (PWild PWild) (EListLit))
(DTypeSig false "applyTripleSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "applyTripleSubs" ((PVar "subs") (PVar "out")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "subs")) (EVar "out")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "applyTripleGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "applyTripleGo" ((PList) (PVar "out") (PVar "cursor") (PVar "acc")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EApp (EVar "stringLength") (EVar "out"))) (EVar "out")) (EVar "acc"))))
(DFunDef false "applyTripleGo" ((PCons (PTuple (PVar "s") (PVar "e") (PVar "raw")) (PVar "rest")) (PVar "out") (PVar "cursor") (PVar "acc")) (EIf (EBinOp "<" (EVar "s") (EVar "cursor")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "cursor")) (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "e")) (EBinOp "::" (EVar "raw") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EVar "s")) (EVar "out")) (EVar "acc"))))))
(DTypeSig false "mayHaveRestorable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "mayHaveRestorable" ((PVar "src")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\"\"\""))) (EVar "src"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r\""))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r#"))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "src")))))
(DTypeSig false "restoreVerbatimLiterals" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "restoreVerbatimLiterals" ((PVar "src") (PVar "formatted")) (EMatch (EApp (EVar "mayHaveRestorable") (EVar "src")) (arm (PCon "False") () (EVar "formatted")) (arm (PCon "True") () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "origToks") (PVar "origSpans")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted")) (arm (PTuple (PVar "fmtToks") (PVar "fmtSpans")) () (EBlock (DoLet false false (PVar "origInfo") (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EApp (EApp (EVar "stringLitSpans") (EVar "origToks")) (EVar "origSpans")))) (DoLet false false (PVar "fmtStrSpans") (EApp (EApp (EVar "stringLitSpans") (EVar "fmtToks")) (EVar "fmtSpans"))) (DoExpr (EApp (EApp (EVar "applyTripleSubs") (EApp (EApp (EVar "tripleStringSubs") (EVar "origInfo")) (EVar "fmtStrSpans"))) (EVar "formatted")))))))))))
