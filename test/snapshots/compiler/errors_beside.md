# META
source_lines=879
stages=DESUGAR,MARK
# SOURCE
-- errors_beside: the name and type errors of the declarations that parse, in a file
-- where another does not.
--
-- The rule is that no error is reported that would go away if only the syntax errors
-- were repaired.  A broken declaration binds names nobody can read off it with
-- certainty, so every doubt is settled by silence:
--
-- * A name error is reported unless the name is written anywhere in the broken text.
--   None is reported when a broken declaration may bind a name it does not spell: an
--   `import` without a closed list of names, a line whose head cannot be read.
--   Nor is a signature without a definition, which is what may be broken.  A field
--   or an effect comes with an `import` that does not spell it, so an unknown one is
--   only reported where no type or import is broken.
-- * A type error is reported when all that is broken is functions, tests and props,
--   for a declaration all of whose names mean what they will mean in the repaired
--   file.  A name a broken function may bind has no known type, unless its signature
--   parsed, and neither has what is defined from it with no signature.  A declaration
--   with a name error is not typed; where one is a type or an impl, or an `import` is
--   wrong, nothing is.
--
-- The file is judged as text: `besideErrors` hands its caller the source with the lines
-- of what is not judged made empty, so every line keeps its number, and the caller
-- checks it as it checks any other text.  A function whose signature parsed and whose
-- body is not judged stands as `f = panic ""`, which has every type.

import char.{isAlphaNumAscii, isDigit, isLowerAscii}
import driver.diagnostic_value.{Diag(..), DiagId(..), Places(..), Severity(..)}
import driver.parse_failures.{
  Salvage(..), failureDiagsOf, failuresIn, parseFailureDiags, salvage,
  unreadDiags
}
import frontend.ast.{
  ConPayload(..), Decl(..), ExternDecl(..), Field(..), IfaceMethod(..),
  LetBind(..), Loc(..), Variant(..), bareDecl
}
import frontend.parse_result.{ParseError}
import list.{drop, dropWhile, head, indexed, reverse, take, takeWhile, sortOn}
import string as S
import string.{
  contains, countOccurrences, join, split, startsWith, toLowerAscii, trim
}
import support.diag_codes.{DiagCode(..), DiagKind(..), codeKind}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup, omSize
}

-- The errors of [src], the text of [path], which failed to parse with [e]: its syntax
-- errors, and beside them the errors of what did parse.  [judge] gives what a check
-- of another text in the place of [path] says of that file; it is asked at most twice.
export
errorsBeside : (String -> <e> List Diag) ->
  String ->
  String ->
  ParseError ->
  <e> List Diag
errorsBeside judge path src e =
  let found = salvage src
  match failuresIn found e
    None => parseFailureDiags path src e
    Some failures =>
      failureDiagsOf path failures
        ++ unreadDiags path found
        ++ besideErrors judge src found

-- ── the pieces of a file ─────────────────────────────────────────────────────

data PieceKind =
  | Signature String
  | Clause String
  -- a declaration that binds the values given
  | Binds (List String)
  | Import
  -- a type, an effect, an interface or an impl: any type may depend on it
  | Shape
  | Unnamed

-- A declaration that parsed: its lines, and the names written in them.
data Piece = Piece {
  pcKind : PieceKind,
  pcFrom : Int,
  pcTo : Int,
  pcWords : List String,
}

-- What a broken stretch of lines may bind.  `Shapes` may be a type, an effect, an
-- interface or an impl, and `Sealed` may bind what it does not spell.
data Broken = Function String Int | Values (List String) | Shapes | Sealed

data Reading = Reading {
  rdRows : List String,
  rdPieces : List Piece,
  rdBroken : List Broken,
  rdBrokenText : String,
  rdBrokenLines : List (Int, Int),
}

besideErrors : (String -> <e> List Diag) -> String -> Salvage -> <e> List Diag
besideErrors judge src found
  | not (readsByLine src) || isEmpty found.svParsed || isSome found.svUnread =
    []
  | otherwise =
    let reading = readingOf src found
    if any isSealed reading.rdBroken then
      []
    else
      let spelled =
        reading.rdBrokenText
          |> namesIn
          |> flatMap (w => w :: toList (gluedName w) ++ gluedConstructors w)
          |> (++ map unbroken (S.words reading.rdBrokenText))
          |> map plainName
          |> (names => omFromNames names omEmpty)
      let start = startOf reading
      let (firstText, firstStubs) = judgedText reading start
      let first = filter (isErrorOutside firstStubs) (judge firstText)
      match (filter isLoadError first, filter isNameError first)
        (load@(_ :: _), _) => load
        ([], wrong) =>
          let isOwed d =
            namesOneOf spelled reading.rdBrokenText d
              || any isShapes reading.rdBroken
                && elem (codeOf d) [Some RUnknownField, Some RUnknownEffect]
              || codeOf d == Some ROrphanSignature
          let named = filter (not << isOwed) wrong
          named ++ typeErrors judge reading start first wrong

-- The type errors that hold whatever the broken text turns out to be: [first] is what
-- was said of the text of [start], [wrong] the name errors in it.
typeErrors : (String -> <e> List Diag) ->
  Reading ->
  Standing ->
  List Diag ->
  List Diag ->
  <e> List Diag
typeErrors judge reading start first wrong
  | any isShapes reading.rdBroken = []
  | otherwise = match settle reading start (flatMap errorLines wrong)
    None => []
    Some settled =>
      let said = match wrong
        [] if omSize settled.stOut == 0
          && omSize settled.stStubs == omSize start.stStubs => first
        _ =>
          let (text, stubs) = judgedText reading settled
          filter (isErrorOutside stubs) (judge text)
      -- The text holds no name without a binding, unless what it left out was not
      -- what this module took it for.
      if any isNameError said || any isLoadError said then
        []
      else
        filter isLasting said

-- Whether the lines of [src] can be told apart as code: each text and comment of
-- several lines is closed, and a line ends where a check says it does.
readsByLine : String -> Bool
readsByLine src =
  let count mark = countOccurrences mark src
  isEven (count "\"\"\"")
    && count "{-" == count "-}"
    && count "\r" == count "\r\n"

isSealed : Broken -> Bool
isSealed Sealed = True
isSealed _ = False

isShapes : Broken -> Bool
isShapes Shapes = True
isShapes _ = False

readingOf : String -> Salvage -> Reading
readingOf src found =
  let rows = split "\n" src
  let grid = arrayFromList rows
  let (kept, lost) = damaged grid found
  let ranges = merged (found.svBroken ++ map ((_, from, to) => (from, to)) lost)
  let codeOf (from, to) =
    filter
      ((_, row) => not (startsWith "--" (trim row)))
      (map (line => (line, rowAt grid line)) [from..=to])
  Reading {
    rdRows = rows,
    rdPieces = map (pieceOf grid) kept,
    rdBroken = flatMap (map brokenOf << chunksOf << codeOf) ranges,
    rdBrokenText = join "\n" (map snd (flatMap codeOf ranges)),
    rdBrokenLines = ranges,
  }

-- [ranges] in order, those that touch as one.
merged : List (Int, Int) -> List (Int, Int)
merged ranges = joined (sortOn fst ranges)

joined : List (Int, Int) -> List (Int, Int)
joined ((a, b) :: (c, d) :: rest)
  | c <= b + 1 = joined ((a, max b d) :: rest)
  | otherwise = (a, b) :: joined ((c, d) :: rest)
joined ranges = ranges

rowAt : Array String -> Int -> String
rowAt grid line =
  if line >= 1 && line <= arrayLength grid then
    arrayGetUnsafe (line - 1) grid
  else
    ""

pieceOf : Array String -> (Decl, Int, Int) -> Piece
pieceOf grid (d, from, to) = Piece {
  pcKind = kindOf d,
  pcFrom = from,
  pcTo = to,
  pcWords = uniqueWords (flatMap (namesIn << rowAt grid) [from..=to]),
}

kindOf : Decl -> PieceKind
kindOf d = match bareDecl d
  DTypeSig _ name _ _ => Signature name
  DFunDef _ name _ _ _ _ => Clause name
  DUse _ _ _ => Import
  DTest _ _ _ _ => Unnamed
  DProp _ _ _ _ _ => Unnamed
  DExtern (ExternDecl { edName = name, ... }) => Binds [name]
  DLetGroup _ binds => Binds (map ((LetBind name _ _ _) => name) binds)
  DAttrib _ inner => kindOf inner
  _ => Shape

startsLower : String -> Bool
startsLower word = any isLowerAscii (stringToChars (S.take 1 word))

-- ── the broken text ──────────────────────────────────────────────────────────

-- [rows] in stretches that each start at the margin, or with a word that starts a
-- declaration.
chunksOf : List (Int, String) -> List (List (Int, String))
chunksOf rows = match dropWhile (isBlankLine << snd) rows
  [] => []
  indented :: rest =>
    let first = (fst indented, onMargin (snd indented))
    let own = takeWhile (not << atMargin << onMargin << snd) rest
    let after = drop (length own) rest
    -- `export` may stand on a line of its own.
    match after
      next :: more if all isModifier (namesIn (snd first)) =>
        chunksOf ((fst first, "\{snd first} \{snd next}") :: own ++ more)
      _ => (first :: own) :: chunksOf after

onMargin : String -> String
onMargin row = if opensOther (S.trimLeft row) then S.trimLeft row else row

atMargin : String -> Bool
atMargin row = not (isBlankLine row) && not (startsWith " " row)

isModifier : String -> Bool
isModifier word = elem word ["export", "public"]

brokenOf : List (Int, String) -> Broken
brokenOf rows =
  let line = option 0 fst (head rows)
  let first = option "" snd (head rows)
  let text = join "\n" (map snd rows)
  let words = namesIn text
  let opened = dropWhile isModifier (namesIn first)
  let opener = option "" identity (head opened)
  let inHead =
    dropWhile isModifier (namesIn (option "" identity (head (split "=" first))))
  let named =
    any
      (name =>
        not (startsLower name) && contains "\{opener} \{name} " "\{first} ")
      (take 1 (drop 1 opened))
  -- What follows the name may be the rest of it, as in `data Tin B = ...`.
  let titled = named && all startsLower (take 1 (drop 2 inHead))
  let shapes isRead = if isRead then Shapes else Sealed
  -- The head of the declaration is not there, or holds no name.
  if opener == "" && startsWithWord first || startsWith " " first then
    Sealed
  else if not (startsWithWord first) then
    if any (w => elem w declOpeners) opened then Sealed else Values words
  else if opener == "import" then
    shapes (listsItsNames text)
  else if elem opener ["impl", "instance", "derive"] then
    Shapes
  else if elem opener ["interface", "class", "trait"] then
    shapes (titled && readsAsInterface first (drop 1 (map snd rows)))
  else if elem opener ["data", "newtype", "record"] then
    shapes (titled && readsAsData text)
  else if elem opener ["type", "effect"] then
    shapes (titled && (opener == "effect" || contains "=" text))
  else if elem opener (["test", "prop"] ++ innerOpeners) then
    -- `in` alone may be the start of `interface`.
    if isEmpty (drop 1 opened)
      || opener == "let" && not (contains "=" first) then
      Sealed
    else
      Values words
  else if not (startsLower opener) then
    if contains "=>" first then Values words else Sealed
  else match (headName first, afterBlank rows)
    (None, _) => shapes (opener /= "extern" && startsWithName opener first text)
    -- `dta T = ...` reads as a clause, and so does `dataT = ...`.
    _ if named || isSome (gluedName opener) => Shapes
    (Some name, []) if not (hasWord "where" first) => Function name line
    -- A stretch that goes on past an empty line may have taken in the start of
    -- another declaration.
    _ => Shapes

-- The name that [word] holds when the space after the word that starts a declaration is
-- missing, as in `dataShape = ...`.
gluedName : String -> Option String
gluedName word =
  let rest opener = S.drop (S.length opener) word
  declOpeners ++ ["export", "public"]
    |> filter (opener => startsWith opener word && rest opener /= "")
    |> map rest
    |> head

-- The constructors that [word] may hold when the space before a payload is missing: `T`
-- of `newtype W = TInt`.
gluedConstructors : String -> List String
gluedConstructors word
  | word == "" || startsLower word = []
  | otherwise = map (n => S.take n word) [1..=S.length word - 1]

-- [text], which holds no space, without what is no part of a name: `Shape` of `Sha)pe`.
unbroken : String -> String
unbroken text = stringConcat (namesIn text)

-- The words that start a declaration, and those that start a line inside one.
declOpeners : List String
declOpeners = [
  "import",
  "data",
  "type",
  "newtype",
  "record",
  "effect",
  "extern",
  "interface",
  "class",
  "trait",
  "impl",
  "instance",
  "derive",
  "test",
  "prop",
]

innerOpeners : List String
innerOpeners = ["let", "if", "then", "else", "match", "do", "where", "in"]

startsWithWord : String -> Bool
startsWithWord row = any isWordChar (stringToChars (S.take 1 row))

hasWord : String -> String -> Bool
hasWord word row = elem word (namesIn row)

-- The name that [row], the first line of a clause, a signature or an `extern`, binds.
-- None when the line can be damaged or cut short before its `=`, `:` or guard: the
-- name it was to bind is then not known.
headName : String -> Option String
headName row =
  let chars = stringToChars row
  let words = dropWhile (w => isModifier w || w == "extern") (namesIn row)
  do
    end <- headEnd chars 0 0
    name <- head words
    let before = namesIn (stringSlice 0 end row)
    guard
      (startsLower name
        && contains "\{name} " "\{stringSlice 0 end row} "
        && not (any (w => elem w declOpeners || elem w innerOpeners) before)
        && not (any isCutName before))
    Some name

-- Whether [word] is the end of a name: a number is not followed by a letter, but in
-- `0x1F` and `1e9`.
isCutName : String -> Bool
isCutName word =
  let chars = stringToChars word
  arrayLength chars > 1
    && isDigit (arrayGetUnsafe 0 chars)
    && not (startsWith "0" word)
    && any (c => not (isDigit c || c == 'e' || c == '_')) chars

-- Whether [row], the first of [text], whose first word is [name] and which has no head that can be read,
-- still spells what it binds: the name stands whole, with more of the line after it,
-- and the line is not an `import` with a misspelt keyword.
startsWithName : String -> String -> String -> Bool
startsWithName name row text =
  let after = option "" snd (S.splitOnce name row)
  startsWith " " after
    && not (isBlankLine after)
    && not (any (mark => contains mark text) [".*", "(..)"])
    && not (any (w => elem w declOpeners) (namesIn after))

-- Where the `=`, `:` or `|` outside brackets is that ends the head of a clause or a
-- signature, all before it being what a pattern is written with.
headEnd : Array Char -> Int -> Int -> Option Int
headEnd chars i depth
  | i >= arrayLength chars = None
  | otherwise =
    let c = arrayGetUnsafe i chars
    let next =
      if i + 1 < arrayLength chars then arrayGetUnsafe (i + 1) chars else ' '
    let isPair = next == c
    let isMark =
      (c == '=' || c == ':' || c == '|')
        && (next == ' ' || i > 0 && arrayGetUnsafe (i - 1) chars == ' ')
    if depth == 0 && isMark && not isPair && next /= '>' then
      Some i
    else if c == ':' && isPair then
      headEnd chars (i + 2) depth
    else if c == '(' || c == '[' || c == '{' then
      headEnd chars (i + 1) (depth + 1)
    else if c == ')' || c == ']' || c == '}' then
      if depth == 0 then None else headEnd chars (i + 1) (depth - 1)
    else if isWordChar c
      || c == ' '
      || depth > 0 && (c == ',' || c == '.' || c == '=' || c == '@') then
      headEnd chars (i + 1) depth
    else
      None

-- Whether every name an `import` takes is written in it: it has a closed list of them,
-- in braces or in parentheses, or takes none but the name of its module.
listsItsNames : String -> Bool
listsItsNames text = match split "{" (S.replaceAll "(" "{" text)
  [path] => match reverse (S.words path)
    alias :: "as" :: _ => isName alias
    words => namesModule words
  [path, taken] => match split "}" (S.replaceAll ")" "}" taken)
    [names, _] =>
      namesModule (reverse (S.words (optionOr path (S.stripSuffix "." path))))
        && not (contains "*" text)
        && any (not << isBlankLine) (split "," names)
        && all (isOneName << namesIn) (split "," names)
        && not (any isNameMark (stringToChars names))
    _ => False
  _ => False

-- Whether [words], the last first, are an `import` and one module: its path gives the
-- qualifier, which no other word of the file spells.
namesModule : List String -> Bool
namesModule [] = False
namesModule (path :: before) =
  not (isImportWord path)
    && all (w => isModifier w || isImportWord w) before
    && all isName (split "." path)

isImportWord : String -> Bool
isImportWord word = elem word ["import", "qualified"]

isName : String -> Bool
isName text =
  namesIn text == [text]
    && not (elem text innerOpeners)
    && not (any isDigit (stringToChars (S.take 1 text)))

isOneName : List String -> Bool
isOneName [] = True
isOneName [name] = isName name
isOneName [name, "as", alias] =
  isName name && isName alias && startsLower name == startsLower alias
isOneName _ = False

isNameMark : Char -> Bool
isNameMark c = not (isWordChar c || c == ' ' || c == ',' || c == '\n')

-- Whether a broken `data` spells its constructors and their fields.
readsAsData : String -> Bool
readsAsData text = match S.splitOnce "=" text
  None => False
  Some (_, after) =>
    let alternatives = split "|" after
    let written = match alternatives
      -- The first `|` may stand before the first constructor.
      first :: rest@(_ :: _) if isBlankLine first => rest
      _ => alternatives
    balanced text
      && all
        (alt =>
          startsWith "{" (trim alt)
            || any (not << startsLower) (take 1 (namesIn alt)))
        written

balanced : String -> Bool
balanced text =
  let count mark = countOccurrences mark text
  count "(" == count ")"
    && count "{" == count "}"
    && count "[" == count "]"
    && isEven (count "\"")

-- Whether a broken `interface` with the head [first] spells its methods.
readsAsInterface : String -> List String -> Bool
readsAsInterface first body =
  let rows = filter (not << isBlankLine) body
  let margin = option 0 indentOf (head rows)
  hasWord "where" first
    && all
      (row => indentOf row > margin || isSome (headName (S.trimLeft row)))
      rows

indentOf : String -> Int
indentOf row = S.length row - S.length (S.trimLeft row)

-- The first name of each line that follows an empty one.
afterBlank : List (Int, String) -> List String
afterBlank ((_, a) :: rest@((_, b) :: _))
  | isBlankLine a && not (isBlankLine b) = take 1 (namesIn b) ++ afterBlank rest
  | otherwise = afterBlank rest
afterBlank _ = []

-- The declarations that parsed, and those of them that may not stand as they were
-- written: a line of a broken declaration that slipped to the margin can read as one,
-- and the declaration it slipped out of ends early.
damaged : Array String ->
  Salvage ->
  (List (Decl, Int, Int), List (Decl, Int, Int))
damaged grid found =
  let after =
    omFromNames (map (intToString << nextLine grid) found.svBroken) omEmpty
  let before =
    fold
      (acc (from, _) => omInsert (intToString (from - 1)) (rowAt grid from) acc)
      omEmpty
      found.svBroken
  let step (kept, lost, touched) (piece@(d, from, to)) =
    let follows = touched == from || omHasKey (intToString from) after
    let slipped = follows && canSlip d
    let cut = match omLookup (intToString to) before
      Some next => endsEarly d next
      None => False
    if slipped || cut then
      (kept, piece :: lost, to + 1)
    else
      (piece :: kept, lost, 0)
  let (kept, lost, _) = fold step ([], [], 0) found.svParsed
  (reverse kept, reverse lost)

-- The line after the last one of a broken stretch that is not empty.
nextLine : Array String -> (Int, Int) -> Int
nextLine grid (from, to)
  | to > from && isBlankLine (rowAt grid to) = nextLine grid (from, to - 1)
  | otherwise = to + 1

-- Whether a line of another declaration's body can read as [d].
canSlip : Decl -> Bool
canSlip d = match bareDecl d
  DTypeSig _ _ _ _ => True
  DFunDef _ _ _ _ _ _ => True
  DLetGroup _ _ => True
  _ => False

-- Whether the broken line [next], right after [d], can be the rest of it.
endsEarly : Decl -> String -> Bool
endsEarly d next = match bareDecl d
  DImpl { ... } => not (opensOther next)
  DInterface { ... } => not (opensOther next)
  _ =>
    not (startsWithWord next) || not (isSome (headName next) || opensOther next)

opensOther : String -> Bool
opensOther row =
  startsWithWord row
    && any (w => isModifier w || elem w declOpeners) (take 1 (namesIn row))

-- ── what is typed ────────────────────────────────────────────────────────────

-- What of a file is left out of the text that is judged: the pieces by number, and the
-- functions that stand as their signature.  [stUnknown] holds the names with no known
-- meaning.
data Standing = Standing {
  stOut : OrdMap Unit,
  stStubs : OrdMap Int,
  stUnknown : OrdMap Unit,
}

-- Only what is broken is left out: the declarations that use it still have names to
-- judge.
startOf : Reading -> Standing
startOf reading =
  let signed = signaturesOf reading
  let step at broken = match broken
    Function name line if omHasKey name signed =>
      { at | stStubs = omInsert name line at.stStubs }
    Function name _ => { at | stUnknown = omInsert name () at.stUnknown }
    Values names => { at | stUnknown = omFromNames names at.stUnknown }
    _ => at
  fold
    step
    Standing { stOut = omEmpty, stStubs = omEmpty, stUnknown = omEmpty }
    reading.rdBroken

-- The functions that can stand as their signature: `panic` must be the prelude's.
signaturesOf : Reading -> OrdMap Int
signaturesOf reading =
  let bindsPanic p = match p.pcKind
    Signature "panic" => True
    Clause "panic" => True
    Import => elem "panic" p.pcWords
    _ => False
  if any bindsPanic reading.rdPieces
    || contains "panic" reading.rdBrokenText then
    omEmpty
  else
    fold
      (acc p => match p.pcKind
        Signature name => omInsert name p.pcFrom acc
        _ => acc)
      omEmpty
      reading.rdPieces

-- [start] with every declaration left out whose names are not all known, those on a
-- line of [wrong] included, and all that follows from them.  None when an `import` or
-- a type, an interface or an impl would be left out.
settle : Reading -> Standing -> List Int -> Option Standing
settle reading start wrong =
  let pieces = arrayFromList reading.rdPieces
  let signed = signaturesOf reading
  let uses =
    fold
      (acc (i, p) =>
        fold
          (m w => omInsert w (i :: option [] identity (omLookup w m)) m)
          acc
          p.pcWords)
      omEmpty
      (filter (not << isImport << snd) (indexed reading.rdPieces))
  let usersOf name = option [] identity (omLookup name uses)
  let wrongLines = omFromNames (map intToString wrong) omEmpty
  let isWrong line = omHasKey (intToString line) wrongLines
  let faulty =
    reading.rdPieces
      |> indexed
      |> filter ((_, p) => any isWrong [p.pcFrom..=p.pcTo])
      |> map fst
  let go at queue = match queue
    [] => Some at
    i :: rest if omHasKey (intToString i) at.stOut => go at rest
    i :: _ if isRelied (arrayGetUnsafe i pieces) => None
    i :: rest =>
      let p = arrayGetUnsafe i pieces
      let out = { at | stOut = omInsert (intToString i) () at.stOut }
      let forget names was =
        let fresh = filter (n => not (omHasKey n was.stUnknown)) names
        (
          { was | stUnknown = omFromNames fresh was.stUnknown },
          flatMap usersOf fresh,
        )
      let (now, more) = match p.pcKind
        Clause name if omHasKey name signed
          && not (omHasKey name out.stUnknown) =>
          let line = optionOr p.pcFrom (omLookup name out.stStubs)
          -- Every clause goes with the first: the stub stands for them all.
          ({ out | stStubs = omInsert name line out.stStubs }, [])
        Clause name => forget [name] out
        Signature name => forget [name] out
        Binds names => forget names out
        _ => (out, [])
      go now (more ++ rest)
  go start (faulty ++ flatMap usersOf (omKeys start.stUnknown))
    |> flatMap (at => match circular reading signed usersOf at
      [] => Some at
      names =>
        go at (flatMap usersOf names)
          |> flatMap (now =>
            if isEmpty (circular reading signed usersOf now) then
              Some now
            else
              None))

-- The functions without a signature that use a stub of [at] and that the body it
-- stands for uses, through others or not.  Such a body has a say in their types: it is
-- one of the uses that decide whether a number's type is left open.
circular : Reading ->
  OrdMap Int ->
  (String -> List Int) ->
  Standing ->
  List String
circular reading signed usersOf at
  | omSize at.stStubs == 0 = []
  | otherwise =
    let pieces = arrayFromList reading.rdPieces
    let binders =
      fold
        (acc (i, p) =>
          fold
            (m name =>
              omInsert name (i :: option [] identity (omLookup name m)) m)
            acc
            (boundBy p))
        omEmpty
        (indexed reading.rdPieces)
    let bindersOf name = option [] identity (omLookup name binders)
    let reached next = reachedFrom (i => next (arrayGetUnsafe i pieces))
    let stubs = omKeys at.stStubs
    let used =
      reached
        (p => flatMap bindersOf p.pcWords)
        (flatMap bindersOf (namesIn reading.rdBrokenText ++ stubs))
    let users =
      reached (p => flatMap usersOf (boundBy p)) (flatMap usersOf stubs)
    reading.rdPieces
      |> indexed
      |> filter ((i, _) =>
        omHasKey (intToString i) used && omHasKey (intToString i) users)
      |> flatMap (boundBy << snd)
      |> filter (name =>
        not (omHasKey name signed) && not (omHasKey name at.stUnknown))

-- The functions that [p] defines.
boundBy : Piece -> List String
boundBy p = match p.pcKind
  Clause name => [name]
  Binds names => names
  _ => []

-- What [next] leads to from [starts], those included.
reachedFrom : (Int -> List Int) -> List Int -> OrdMap Unit
reachedFrom next starts =
  let go seen queue = match queue
    [] => seen
    i :: rest if omHasKey (intToString i) seen => go seen rest
    i :: rest => go (omInsert (intToString i) () seen) (next i ++ rest)
  go omEmpty starts

-- Whether the type of any declaration may rest on [p].
isRelied : Piece -> Bool
isRelied p = match p.pcKind
  Shape => True
  _ => isImport p

isImport : Piece -> Bool
isImport p = match p.pcKind
  Import => True
  _ => False

-- The text with what [at] leaves out made empty and its stubs put in, and the lines of
-- the stubs.
judgedText : Reading -> Standing -> (String, OrdMap Unit)
judgedText reading at =
  let stubs =
    filter ((name, _) => not (omHasKey name at.stUnknown)) (stubsOf at)
  let stubbed = omFromNames (map fst stubs) omEmpty
  -- With nothing else out, what uses an unknown name still has names to judge.
  let isGone name = omSize at.stOut > 0 && omHasKey name at.stUnknown
  let isOut (i, p) =
    omHasKey (intToString i) at.stOut
      || (match p.pcKind
        Clause name => omHasKey name stubbed || isGone name
        Signature name => isGone name
        _ => False)
  let ranges =
    reading.rdBrokenLines
      ++ map
        ((_, p) => (p.pcFrom, p.pcTo))
        (filter isOut (indexed reading.rdPieces))
  let rows = arrayFromList reading.rdRows
  let blank (from, to) =
    each
      (line =>
        if line >= 1 && line <= arrayLength rows then
          arraySetUnsafe (line - 1) "" rows)
      [from..=to]
  each blank ranges
  each
    ((name, line) => arraySetUnsafe (line - 1) "\{name} = panic \"\"" rows)
    stubs
  (
    join "\n" (toList rows),
    omFromNames (map (intToString << snd) stubs) omEmpty,
  )

stubsOf : Standing -> List (String, Int)
stubsOf at =
  filterMap
    (name => map (line => (name, line)) (omLookup name at.stStubs))
    (omKeys at.stStubs)

-- ── the errors ───────────────────────────────────────────────────────────────

errorLines : Diag -> List Int
errorLines (Diag _ _ _ at _ _ others) =
  let own = map ((Loc _ line _ _ _) => line) (toList at)
  own
    ++ (match others
      AlsoAt _ more => flatMap errorLines more
      _ => [])

isErrorOutside : OrdMap Unit -> Diag -> Bool
isErrorOutside stubs (d@(Diag sev _ _ at _ _ _)) =
  sev == SevError
    && isSome at
    && not
      (any (line => omHasKey (intToString line) stubs) (take 1 (errorLines d)))

codeOf : Diag -> Option DiagCode
codeOf (Diag _ (Coded code) _ _ _ _ _) = Some code
codeOf _ = None

isLoadError : Diag -> Bool
isLoadError d = codeOf d == Some RModuleLoad

isNameError : Diag -> Bool
isNameError d = any (code => codeKind code == DkResolve) (codeOf d)

-- Whether the name [d] is about may be one the broken text [text] binds, [spelled]
-- being the names in it.  An error about a name shows it in backticks.
namesOneOf : OrdMap Unit -> String -> Diag -> Bool
namesOneOf spelled text (Diag _ _ msg _ _ _ _) =
  any
    (quoted => match namesIn quoted
      [] => contains quoted text
      parts => any (part => omHasKey (plainName part) spelled) parts)
    (quotedIn msg)

quotedIn : String -> List String
quotedIn msg =
  split "`" msg |> indexed |> filter ((i, _) => i % 2 == 1) |> map snd

-- A name as its module's qualifier and its own spelling both give it.
plainName : String -> String
plainName word = toLowerAscii (stringConcat (split "_" word))

-- Whether the type error [d] holds whatever a function left out of the text adds: more
-- code adds constraints and takes none away.
isLasting : Diag -> Bool
isLasting d = any (code => elem code lastingCodes) (codeOf d)

lastingCodes : List DiagCode
lastingCodes = [
  TTypeMismatch,
  TInfiniteType,
  TNotAFunction,
  TPatternArity,
  TMissingField,
  TUnknownField,
  TUnknownRecord,
  TFieldNotInAllCtors,
  TRepeatedField,
  TBangOnBool,
  TBindOutsideDo,
  TDoNotMonad,
  TEffectLeak,
  TAliasArity,
  TTypeTooGeneral,
  TMethodMismatch,
  TConflictingImpl,
  TAbstractField,
  TRecursiveAlias,
  TUpdateMultiCtor,
  TVariantUpdateBase,
  TOrPatternBinderTypes,
  TNonrecValueLet,
  TUnknownCtor,
  TNoImpl,
  TMissingConstraint,
  TIncompleteImpl,
  TMissingSuperImpl,
]

-- ── words ────────────────────────────────────────────────────────────────────

-- The names and numbers of [text], keywords included.
namesIn : String -> List String
namesIn text =
  text
    |> stringToChars
    |> map (c => if isWordChar c then c else ' ')
    |> stringFromChars
    |> S.words

isWordChar : Char -> Bool
isWordChar c = isAlphaNumAscii c || c == '_' || c == '\''

uniqueWords : List String -> List String
uniqueWords words = omKeys (omFromNames words omEmpty)

isBlankLine : String -> Bool
isBlankLine row = trim row == ""
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false) (mem "isDigit" false) (mem "isLowerAscii" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "DiagId" true) (mem "Places" true) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "Salvage" true) (mem "failureDiagsOf" false) (mem "failuresIn" false) (mem "parseFailureDiags" false) (mem "salvage" false) (mem "unreadDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Variant" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "head" false) (mem "indexed" false) (mem "reverse" false) (mem "take" false) (mem "takeWhile" false) (mem "sortOn" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "countOccurrences" false) (mem "join" false) (mem "split" false) (mem "startsWith" false) (mem "toLowerAscii" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "DiagKind" true) (mem "codeKind" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DTypeSig true "errorsBeside" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "errorsBeside" ((PVar "judge") (PVar "path") (PVar "src") (PVar "e")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "salvage") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "failuresIn") (EVar "found")) (EVar "e")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "path")) (EVar "src")) (EVar "e"))) (arm (PCon "Some" (PVar "failures")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "failureDiagsOf") (EVar "path")) (EVar "failures")) (EApp (EApp (EVar "unreadDiags") (EVar "path")) (EVar "found"))) (EApp (EApp (EApp (EVar "besideErrors") (EVar "judge")) (EVar "src")) (EVar "found"))))))))
(DData Private "PieceKind" () ((variant "Signature" (ConPos (TyCon "String"))) (variant "Clause" (ConPos (TyCon "String"))) (variant "Binds" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Import" (ConPos)) (variant "Shape" (ConPos)) (variant "Unnamed" (ConPos))) ())
(DData Private "Piece" () ((variant "Piece" (ConNamed (field "pcKind" (TyCon "PieceKind")) (field "pcFrom" (TyCon "Int")) (field "pcTo" (TyCon "Int")) (field "pcWords" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Broken" () ((variant "Function" (ConPos (TyCon "String") (TyCon "Int"))) (variant "Values" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Shapes" (ConPos)) (variant "Sealed" (ConPos))) ())
(DData Private "Reading" () ((variant "Reading" (ConNamed (field "rdRows" (TyApp (TyCon "List") (TyCon "String"))) (field "rdPieces" (TyApp (TyCon "List") (TyCon "Piece"))) (field "rdBroken" (TyApp (TyCon "List") (TyCon "Broken"))) (field "rdBrokenText" (TyCon "String")) (field "rdBrokenLines" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))) ())
(DTypeSig false "besideErrors" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyFun (TyCon "Salvage") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "besideErrors" ((PVar "judge") (PVar "src") (PVar "found")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "readsByLine") (EVar "src"))) (EApp (EVar "isEmpty") (EFieldAccess (EVar "found") "svParsed"))) (EApp (EVar "isSome") (EFieldAccess (EVar "found") "svUnread"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "reading") (EApp (EApp (EVar "readingOf") (EVar "src")) (EVar "found"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isSealed")) (EFieldAccess (EVar "reading") "rdBroken")) (EListLit) (EBlock (DoLet false false (PVar "spelled") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "reading") "rdBrokenText") (EVar "namesIn")) (EApp (EVar "flatMap") (ELam ((PVar "w")) (EBinOp "::" (EVar "w") (EBinOp "++" (EApp (EVar "toList") (EApp (EVar "gluedName") (EVar "w"))) (EApp (EVar "gluedConstructors") (EVar "w"))))))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (EApp (EApp (EVar "map") (EVar "unbroken")) (EApp (EVar "S.words") (EFieldAccess (EVar "reading") "rdBrokenText")))))) (EApp (EVar "map") (EVar "plainName"))) (ELam ((PVar "names")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))))) (DoLet false false (PVar "start") (EApp (EVar "startOf") (EVar "reading"))) (DoLet false false (PTuple (PVar "firstText") (PVar "firstStubs")) (EApp (EApp (EVar "judgedText") (EVar "reading")) (EVar "start"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "filter") (EApp (EVar "isErrorOutside") (EVar "firstStubs"))) (EApp (EVar "judge") (EVar "firstText")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "filter") (EVar "isLoadError")) (EVar "first")) (EApp (EApp (EVar "filter") (EVar "isNameError")) (EVar "first"))) (arm (PTuple (PAs "load" (PCons PWild PWild)) PWild) () (EVar "load")) (arm (PTuple (PList) (PVar "wrong")) () (EBlock (DoLet false true (PVar "isOwed") (ELam ((PVar "d")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "namesOneOf") (EVar "spelled")) (EFieldAccess (EVar "reading") "rdBrokenText")) (EVar "d")) (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "isShapes")) (EFieldAccess (EVar "reading") "rdBroken")) (EApp (EApp (EVar "elem") (EApp (EVar "codeOf") (EVar "d"))) (EListLit (EApp (EVar "Some") (EVar "RUnknownField")) (EApp (EVar "Some") (EVar "RUnknownEffect")))))) (EBinOp "==" (EApp (EVar "codeOf") (EVar "d")) (EApp (EVar "Some") (EVar "ROrphanSignature")))))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isOwed"))) (EVar "wrong"))) (DoExpr (EBinOp "++" (EVar "named") (EApp (EApp (EApp (EApp (EApp (EVar "typeErrors") (EVar "judge")) (EVar "reading")) (EVar "start")) (EVar "first")) (EVar "wrong")))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "typeErrors" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "Reading") (TyFun (TyCon "Standing") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "typeErrors" ((PVar "judge") (PVar "reading") (PVar "start") (PVar "first") (PVar "wrong")) (EIf (EApp (EApp (EVar "any") (EVar "isShapes")) (EFieldAccess (EVar "reading") "rdBroken")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "settle") (EVar "reading")) (EVar "start")) (EApp (EApp (EVar "flatMap") (EVar "errorLines")) (EVar "wrong"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "settled")) () (EBlock (DoLet false false (PVar "said") (EMatch (EVar "wrong") (arm (PList) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "settled") "stOut")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "settled") "stStubs")) (EApp (EVar "omSize") (EFieldAccess (EVar "start") "stStubs")))))) (EVar "first")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "text") (PVar "stubs")) (EApp (EApp (EVar "judgedText") (EVar "reading")) (EVar "settled"))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "isErrorOutside") (EVar "stubs"))) (EApp (EVar "judge") (EVar "text")))))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (EVar "isNameError")) (EVar "said")) (EApp (EApp (EVar "any") (EVar "isLoadError")) (EVar "said"))) (EListLit) (EApp (EApp (EVar "filter") (EVar "isLasting")) (EVar "said"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readsByLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "readsByLine" ((PVar "src")) (EBlock (DoLet false true (PVar "count") (ELam ((PVar "mark")) (EApp (EApp (EVar "countOccurrences") (EVar "mark")) (EVar "src")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEven") (EApp (EVar "count") (ELit (LString "\"\"\"")))) (EBinOp "==" (EApp (EVar "count") (ELit (LString "{-"))) (EApp (EVar "count") (ELit (LString "-}"))))) (EBinOp "==" (EApp (EVar "count") (ELit (LString "\r"))) (EApp (EVar "count") (ELit (LString "\r\n"))))))))
(DTypeSig false "isSealed" (TyFun (TyCon "Broken") (TyCon "Bool")))
(DFunDef false "isSealed" ((PCon "Sealed")) (EVar "True"))
(DFunDef false "isSealed" (PWild) (EVar "False"))
(DTypeSig false "isShapes" (TyFun (TyCon "Broken") (TyCon "Bool")))
(DFunDef false "isShapes" ((PCon "Shapes")) (EVar "True"))
(DFunDef false "isShapes" (PWild) (EVar "False"))
(DTypeSig false "readingOf" (TyFun (TyCon "String") (TyFun (TyCon "Salvage") (TyCon "Reading"))))
(DFunDef false "readingOf" ((PVar "src") (PVar "found")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PVar "grid") (EApp (EVar "arrayFromList") (EVar "rows"))) (DoLet false false (PTuple (PVar "kept") (PVar "lost")) (EApp (EApp (EVar "damaged") (EVar "grid")) (EVar "found"))) (DoLet false false (PVar "ranges") (EApp (EVar "merged") (EBinOp "++" (EFieldAccess (EVar "found") "svBroken") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "from") (PVar "to"))) (ETuple (EVar "from") (EVar "to")))) (EVar "lost"))))) (DoLet false true (PVar "codeOf") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "row"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EApp (EVar "trim") (EVar "row")))))) (EApp (EApp (EVar "map") (ELam ((PVar "line")) (ETuple (EVar "line") (EApp (EApp (EVar "rowAt") (EVar "grid")) (EVar "line"))))) (ERangeList (EVar "from") (EVar "to") true))))) (DoExpr (ERecordCreate "Reading" ((fa "rdRows" (EVar "rows")) (fa "rdPieces" (EApp (EApp (EVar "map") (EApp (EVar "pieceOf") (EVar "grid"))) (EVar "kept"))) (fa "rdBroken" (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EBinOp "<<" (EApp (EVar "map") (EVar "brokenOf")) (EVar "chunksOf")) (EVar "codeOf"))) (EVar "ranges"))) (fa "rdBrokenText" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "flatMap") (EVar "codeOf")) (EVar "ranges"))))) (fa "rdBrokenLines" (EVar "ranges")))))))
(DTypeSig false "merged" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "merged" ((PVar "ranges")) (EApp (EVar "joined") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "ranges"))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "joined" ((PCons (PTuple (PVar "a") (PVar "b")) (PCons (PTuple (PVar "c") (PVar "d")) (PVar "rest")))) (EIf (EBinOp "<=" (EVar "c") (EBinOp "+" (EVar "b") (ELit (LInt 1)))) (EApp (EVar "joined") (EBinOp "::" (ETuple (EVar "a") (EApp (EApp (EVar "max") (EVar "b")) (EVar "d"))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "a") (EVar "b")) (EApp (EVar "joined") (EBinOp "::" (ETuple (EVar "c") (EVar "d")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "joined" ((PVar "ranges")) (EVar "ranges"))
(DTypeSig false "rowAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "rowAt" ((PVar "grid") (PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (ELit (LInt 1))) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "grid")))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "grid")) (ELit (LString ""))))
(DTypeSig false "pieceOf" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")) (TyCon "Piece"))))
(DFunDef false "pieceOf" ((PVar "grid") (PTuple (PVar "d") (PVar "from") (PVar "to"))) (ERecordCreate "Piece" ((fa "pcKind" (EApp (EVar "kindOf") (EVar "d"))) (fa "pcFrom" (EVar "from")) (fa "pcTo" (EVar "to")) (fa "pcWords" (EApp (EVar "uniqueWords") (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EVar "namesIn") (EApp (EVar "rowAt") (EVar "grid")))) (ERangeList (EVar "from") (EVar "to") true)))))))
(DTypeSig false "kindOf" (TyFun (TyCon "Decl") (TyCon "PieceKind")))
(DFunDef false "kindOf" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EApp (EVar "Signature") (EVar "name"))) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EVar "Clause") (EVar "name"))) (arm (PCon "DUse" PWild PWild PWild) () (EVar "Import")) (arm (PCon "DTest" PWild PWild PWild PWild) () (EVar "Unnamed")) (arm (PCon "DProp" PWild PWild PWild PWild PWild) () (EVar "Unnamed")) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "name"))) true)) () (EApp (EVar "Binds") (EListLit (EVar "name")))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EVar "Binds") (EApp (EApp (EVar "map") (ELam ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "binds")))) (arm (PCon "DAttrib" PWild (PVar "inner")) () (EApp (EVar "kindOf") (EVar "inner"))) (arm PWild () (EVar "Shape"))))
(DTypeSig false "startsLower" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsLower" ((PVar "word")) (EApp (EApp (EVar "any") (EVar "isLowerAscii")) (EApp (EVar "stringToChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "word")))))
(DTypeSig false "chunksOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "chunksOf" ((PVar "rows")) (EMatch (EApp (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "isBlankLine") (EVar "snd"))) (EVar "rows")) (arm (PList) () (EListLit)) (arm (PCons (PVar "indented") (PVar "rest")) () (EBlock (DoLet false false (PVar "first") (ETuple (EApp (EVar "fst") (EVar "indented")) (EApp (EVar "onMargin") (EApp (EVar "snd") (EVar "indented"))))) (DoLet false false (PVar "own") (EApp (EApp (EVar "takeWhile") (EBinOp "<<" (EBinOp "<<" (EBinOp "<<" (EVar "not") (EVar "atMargin")) (EVar "onMargin")) (EVar "snd"))) (EVar "rest"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "drop") (EApp (EVar "length") (EVar "own"))) (EVar "rest"))) (DoExpr (EMatch (EVar "after") (arm (PCons (PVar "next") (PVar "more")) ((GBool (EApp (EApp (EVar "all") (EVar "isModifier")) (EApp (EVar "namesIn") (EApp (EVar "snd") (EVar "first")))))) (EApp (EVar "chunksOf") (EBinOp "::" (ETuple (EApp (EVar "fst") (EVar "first")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "first")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "next")))) (ELit (LString "")))) (EBinOp "++" (EVar "own") (EVar "more"))))) (arm PWild () (EBinOp "::" (EBinOp "::" (EVar "first") (EVar "own")) (EApp (EVar "chunksOf") (EVar "after"))))))))))
(DTypeSig false "onMargin" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "onMargin" ((PVar "row")) (EIf (EApp (EVar "opensOther") (EApp (EVar "S.trimLeft") (EVar "row"))) (EApp (EVar "S.trimLeft") (EVar "row")) (EVar "row")))
(DTypeSig false "atMargin" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "atMargin" ((PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isBlankLine") (EVar "row"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "row")))))
(DTypeSig false "isModifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isModifier" ((PVar "word")) (EApp (EApp (EVar "elem") (EVar "word")) (EListLit (ELit (LString "export")) (ELit (LString "public")))))
(DTypeSig false "brokenOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Broken")))
(DFunDef false "brokenOf" ((PVar "rows")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (EVar "fst")) (EApp (EVar "head") (EVar "rows")))) (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EApp (EVar "head") (EVar "rows")))) (DoLet false false (PVar "text") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "rows")))) (DoLet false false (PVar "words") (EApp (EVar "namesIn") (EVar "text"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "dropWhile") (EVar "isModifier")) (EApp (EVar "namesIn") (EVar "first")))) (DoLet false false (PVar "opener") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EVar "head") (EVar "opened")))) (DoLet false false (PVar "inHead") (EApp (EApp (EVar "dropWhile") (EVar "isModifier")) (EApp (EVar "namesIn") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString "="))) (EVar "first"))))))) (DoLet false false (PVar "named") (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "startsLower") (EVar "name"))) (EApp (EApp (EVar "contains") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "opener"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " "))))))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "opened"))))) (DoLet false false (PVar "titled") (EBinOp "&&" (EVar "named") (EApp (EApp (EVar "all") (EVar "startsLower")) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "drop") (ELit (LInt 2))) (EVar "inHead")))))) (DoLet false true (PVar "shapes") (ELam ((PVar "isRead")) (EIf (EVar "isRead") (EVar "Shapes") (EVar "Sealed")))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "opener") (ELit (LString ""))) (EApp (EVar "startsWithWord") (EVar "first"))) (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "first"))) (EVar "Sealed") (EIf (EApp (EVar "not") (EApp (EVar "startsWithWord") (EVar "first"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "w")) (EApp (EApp (EVar "elem") (EVar "w")) (EVar "declOpeners")))) (EVar "opened")) (EVar "Sealed") (EApp (EVar "Values") (EVar "words"))) (EIf (EBinOp "==" (EVar "opener") (ELit (LString "import"))) (EApp (EVar "shapes") (EApp (EVar "listsItsNames") (EVar "text"))) (EIf (EApp (EApp (EVar "elem") (EVar "opener")) (EListLit (ELit (LString "impl")) (ELit (LString "instance")) (ELit (LString "derive")))) (EVar "Shapes") (EIf (EApp (EApp (EVar "elem") (EVar "opener")) (EListLit (ELit (LString "interface")) (ELit (LString "class")) (ELit (LString "trait")))) (EApp (EVar "shapes") (EBinOp "&&" (EVar "titled") (EApp (EApp (EVar "readsAsInterface") (EVar "first")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "rows")))))) (EIf (EApp (EApp (EVar "elem") (EVar "opener")) (EListLit (ELit (LString "data")) (ELit (LString "newtype")) (ELit (LString "record")))) (EApp (EVar "shapes") (EBinOp "&&" (EVar "titled") (EApp (EVar "readsAsData") (EVar "text")))) (EIf (EApp (EApp (EVar "elem") (EVar "opener")) (EListLit (ELit (LString "type")) (ELit (LString "effect")))) (EApp (EVar "shapes") (EBinOp "&&" (EVar "titled") (EBinOp "||" (EBinOp "==" (EVar "opener") (ELit (LString "effect"))) (EApp (EApp (EVar "contains") (ELit (LString "="))) (EVar "text"))))) (EIf (EApp (EApp (EVar "elem") (EVar "opener")) (EBinOp "++" (EListLit (ELit (LString "test")) (ELit (LString "prop"))) (EVar "innerOpeners"))) (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "opened"))) (EBinOp "&&" (EBinOp "==" (EVar "opener") (ELit (LString "let"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "="))) (EVar "first"))))) (EVar "Sealed") (EApp (EVar "Values") (EVar "words"))) (EIf (EApp (EVar "not") (EApp (EVar "startsLower") (EVar "opener"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "=>"))) (EVar "first")) (EApp (EVar "Values") (EVar "words")) (EVar "Sealed")) (EMatch (ETuple (EApp (EVar "headName") (EVar "first")) (EApp (EVar "afterBlank") (EVar "rows"))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "shapes") (EBinOp "&&" (EBinOp "/=" (EVar "opener") (ELit (LString "extern"))) (EApp (EApp (EApp (EVar "startsWithName") (EVar "opener")) (EVar "first")) (EVar "text"))))) (arm PWild ((GBool (EBinOp "||" (EVar "named") (EApp (EVar "isSome") (EApp (EVar "gluedName") (EVar "opener")))))) (EVar "Shapes")) (arm (PTuple (PCon "Some" (PVar "name")) (PList)) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "hasWord") (ELit (LString "where"))) (EVar "first"))))) (EApp (EApp (EVar "Function") (EVar "name")) (EVar "line"))) (arm PWild () (EVar "Shapes")))))))))))))))
(DTypeSig false "gluedName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "gluedName" ((PVar "word")) (EBlock (DoLet false true (PVar "rest") (ELam ((PVar "opener")) (EApp (EApp (EVar "S.drop") (EApp (EVar "S.length") (EVar "opener"))) (EVar "word")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EVar "declOpeners") (EListLit (ELit (LString "export")) (ELit (LString "public")))) (EApp (EVar "filter") (ELam ((PVar "opener")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "opener")) (EVar "word")) (EBinOp "/=" (EApp (EVar "rest") (EVar "opener")) (ELit (LString ""))))))) (EApp (EVar "map") (EVar "rest"))) (EVar "head")))))
(DTypeSig false "gluedConstructors" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gluedConstructors" ((PVar "word")) (EIf (EBinOp "||" (EBinOp "==" (EVar "word") (ELit (LString ""))) (EApp (EVar "startsLower") (EVar "word"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "S.take") (EVar "n")) (EVar "word")))) (ERangeList (ELit (LInt 1)) (EBinOp "-" (EApp (EVar "S.length") (EVar "word")) (ELit (LInt 1))) true)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unbroken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unbroken" ((PVar "text")) (EApp (EVar "stringConcat") (EApp (EVar "namesIn") (EVar "text"))))
(DTypeSig false "declOpeners" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "declOpeners" () (EListLit (ELit (LString "import")) (ELit (LString "data")) (ELit (LString "type")) (ELit (LString "newtype")) (ELit (LString "record")) (ELit (LString "effect")) (ELit (LString "extern")) (ELit (LString "interface")) (ELit (LString "class")) (ELit (LString "trait")) (ELit (LString "impl")) (ELit (LString "instance")) (ELit (LString "derive")) (ELit (LString "test")) (ELit (LString "prop"))))
(DTypeSig false "innerOpeners" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "innerOpeners" () (EListLit (ELit (LString "let")) (ELit (LString "if")) (ELit (LString "then")) (ELit (LString "else")) (ELit (LString "match")) (ELit (LString "do")) (ELit (LString "where")) (ELit (LString "in"))))
(DTypeSig false "startsWithWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithWord" ((PVar "row")) (EApp (EApp (EVar "any") (EVar "isWordChar")) (EApp (EVar "stringToChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "row")))))
(DTypeSig false "hasWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasWord" ((PVar "word") (PVar "row")) (EApp (EApp (EVar "elem") (EVar "word")) (EApp (EVar "namesIn") (EVar "row"))))
(DTypeSig false "headName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headName" ((PVar "row")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "row"))) (DoLet false false (PVar "words") (EApp (EApp (EVar "dropWhile") (ELam ((PVar "w")) (EBinOp "||" (EApp (EVar "isModifier") (EVar "w")) (EBinOp "==" (EVar "w") (ELit (LString "extern")))))) (EApp (EVar "namesIn") (EVar "row")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (ELit (LInt 0))) (ELit (LInt 0)))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "words"))) (ELam ((PVar "name")) (ELet false (PVar "before") (EApp (EVar "namesIn") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "end")) (EVar "row"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "guard") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "startsLower") (EVar "name")) (EApp (EApp (EVar "contains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "end")) (EVar "row")))) (ELit (LString " "))))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "w")) (EBinOp "||" (EApp (EApp (EVar "elem") (EVar "w")) (EVar "declOpeners")) (EApp (EApp (EVar "elem") (EVar "w")) (EVar "innerOpeners"))))) (EVar "before")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isCutName")) (EVar "before")))))) (ELam (PWild) (EApp (EVar "Some") (EVar "name"))))))))))))
(DTypeSig false "isCutName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCutName" ((PVar "word")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "word"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 1))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "0"))) (EVar "word")))) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "e")))) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))) (EVar "chars"))))))
(DTypeSig false "startsWithName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "startsWithName" ((PVar "name") (PVar "row") (PVar "text")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EApp (EApp (EVar "S.splitOnce") (EVar "name")) (EVar "row")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "after")) (EApp (EVar "not") (EApp (EVar "isBlankLine") (EVar "after")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "text")))) (EListLit (ELit (LString ".*")) (ELit (LString "(..)")))))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "w")) (EApp (EApp (EVar "elem") (EVar "w")) (EVar "declOpeners")))) (EApp (EVar "namesIn") (EVar "after"))))))))
(DTypeSig false "headEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "headEnd" ((PVar "chars") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars"))) (DoLet false false (PVar "next") (EIf (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar " ")))) (DoLet false false (PVar "isPair") (EBinOp "==" (EVar "next") (EVar "c"))) (DoLet false false (PVar "isMark") (EBinOp "&&" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EBinOp "==" (EVar "c") (ELit (LChar ":")))) (EBinOp "==" (EVar "c") (ELit (LChar "|")))) (EBinOp "||" (EBinOp "==" (EVar "next") (ELit (LChar " "))) (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar " "))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "isMark")) (EApp (EVar "not") (EVar "isPair"))) (EBinOp "/=" (EVar "next") (ELit (LChar ">")))) (EApp (EVar "Some") (EVar "i")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar ":"))) (EVar "isPair")) (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isWordChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ","))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "==" (EVar "c") (ELit (LChar "@")))))) (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "None")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "listsItsNames" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "listsItsNames" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "{"))) (EApp (EApp (EApp (EVar "S.replaceAll") (ELit (LString "("))) (ELit (LString "{"))) (EVar "text"))) (arm (PList (PVar "path")) () (EMatch (EApp (EVar "reverse") (EApp (EVar "S.words") (EVar "path"))) (arm (PCons (PVar "alias") (PCons (PLit (LString "as")) PWild)) () (EApp (EVar "isName") (EVar "alias"))) (arm (PVar "words") () (EApp (EVar "namesModule") (EVar "words"))))) (arm (PList (PVar "path") (PVar "taken")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString "}"))) (EApp (EApp (EApp (EVar "S.replaceAll") (ELit (LString ")"))) (ELit (LString "}"))) (EVar "taken"))) (arm (PList (PVar "names") PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "namesModule") (EApp (EVar "reverse") (EApp (EVar "S.words") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "S.stripSuffix") (ELit (LString "."))) (EVar "path")))))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "*"))) (EVar "text")))) (EApp (EApp (EVar "any") (EBinOp "<<" (EVar "not") (EVar "isBlankLine"))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "names")))) (EApp (EApp (EVar "all") (EBinOp "<<" (EVar "isOneName") (EVar "namesIn"))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "names")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isNameMark")) (EApp (EVar "stringToChars") (EVar "names")))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "namesModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "namesModule" ((PList)) (EVar "False"))
(DFunDef false "namesModule" ((PCons (PVar "path") (PVar "before"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isImportWord") (EVar "path"))) (EApp (EApp (EVar "all") (ELam ((PVar "w")) (EBinOp "||" (EApp (EVar "isModifier") (EVar "w")) (EApp (EVar "isImportWord") (EVar "w"))))) (EVar "before"))) (EApp (EApp (EVar "all") (EVar "isName")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path")))))
(DTypeSig false "isImportWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportWord" ((PVar "word")) (EApp (EApp (EVar "elem") (EVar "word")) (EListLit (ELit (LString "import")) (ELit (LString "qualified")))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "text")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "namesIn") (EVar "text")) (EListLit (EVar "text"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "text")) (EVar "innerOpeners")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isDigit")) (EApp (EVar "stringToChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "text")))))))
(DTypeSig false "isOneName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isOneName" ((PList)) (EVar "True"))
(DFunDef false "isOneName" ((PList (PVar "name"))) (EApp (EVar "isName") (EVar "name")))
(DFunDef false "isOneName" ((PList (PVar "name") (PLit (LString "as")) (PVar "alias"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isName") (EVar "name")) (EApp (EVar "isName") (EVar "alias"))) (EBinOp "==" (EApp (EVar "startsLower") (EVar "name")) (EApp (EVar "startsLower") (EVar "alias")))))
(DFunDef false "isOneName" (PWild) (EVar "False"))
(DTypeSig false "isNameMark" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isNameMark" ((PVar "c")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isWordChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar ",")))) (EBinOp "==" (EVar "c") (ELit (LChar "\n"))))))
(DTypeSig false "readsAsData" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "readsAsData" ((PVar "text")) (EMatch (EApp (EApp (EVar "S.splitOnce") (ELit (LString "="))) (EVar "text")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple PWild (PVar "after"))) () (EBlock (DoLet false false (PVar "alternatives") (EApp (EApp (EVar "split") (ELit (LString "|"))) (EVar "after"))) (DoLet false false (PVar "written") (EMatch (EVar "alternatives") (arm (PCons (PVar "first") (PAs "rest" (PCons PWild PWild))) ((GBool (EApp (EVar "isBlankLine") (EVar "first")))) (EVar "rest")) (arm PWild () (EVar "alternatives")))) (DoExpr (EBinOp "&&" (EApp (EVar "balanced") (EVar "text")) (EApp (EApp (EVar "all") (ELam ((PVar "alt")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "{"))) (EApp (EVar "trim") (EVar "alt"))) (EApp (EApp (EVar "any") (EBinOp "<<" (EVar "not") (EVar "startsLower"))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "namesIn") (EVar "alt"))))))) (EVar "written"))))))))
(DTypeSig false "balanced" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "balanced" ((PVar "text")) (EBlock (DoLet false true (PVar "count") (ELam ((PVar "mark")) (EApp (EApp (EVar "countOccurrences") (EVar "mark")) (EVar "text")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "count") (ELit (LString "("))) (EApp (EVar "count") (ELit (LString ")")))) (EBinOp "==" (EApp (EVar "count") (ELit (LString "{"))) (EApp (EVar "count") (ELit (LString "}"))))) (EBinOp "==" (EApp (EVar "count") (ELit (LString "["))) (EApp (EVar "count") (ELit (LString "]"))))) (EApp (EVar "isEven") (EApp (EVar "count") (ELit (LString "\""))))))))
(DTypeSig false "readsAsInterface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "readsAsInterface" ((PVar "first") (PVar "body")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isBlankLine"))) (EVar "body"))) (DoLet false false (PVar "margin") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (EVar "indentOf")) (EApp (EVar "head") (EVar "rows")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "hasWord") (ELit (LString "where"))) (EVar "first")) (EApp (EApp (EVar "all") (ELam ((PVar "row")) (EBinOp "||" (EBinOp ">" (EApp (EVar "indentOf") (EVar "row")) (EVar "margin")) (EApp (EVar "isSome") (EApp (EVar "headName") (EApp (EVar "S.trimLeft") (EVar "row"))))))) (EVar "rows"))))))
(DTypeSig false "indentOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "indentOf" ((PVar "row")) (EBinOp "-" (EApp (EVar "S.length") (EVar "row")) (EApp (EVar "S.length") (EApp (EVar "S.trimLeft") (EVar "row")))))
(DTypeSig false "afterBlank" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "afterBlank" ((PCons (PTuple PWild (PVar "a")) (PAs "rest" (PCons (PTuple PWild (PVar "b")) PWild)))) (EIf (EBinOp "&&" (EApp (EVar "isBlankLine") (EVar "a")) (EApp (EVar "not") (EApp (EVar "isBlankLine") (EVar "b")))) (EBinOp "++" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "namesIn") (EVar "b"))) (EApp (EVar "afterBlank") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "afterBlank") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "afterBlank" (PWild) (EListLit))
(DTypeSig false "damaged" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Salvage") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "damaged" ((PVar "grid") (PVar "found")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "intToString") (EApp (EVar "nextLine") (EVar "grid")))) (EFieldAccess (EVar "found") "svBroken"))) (EVar "omEmpty"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "from") PWild)) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EBinOp "-" (EVar "from") (ELit (LInt 1))))) (EApp (EApp (EVar "rowAt") (EVar "grid")) (EVar "from"))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "found") "svBroken"))) (DoLet false true (PVar "step") (ELam ((PTuple (PVar "kept") (PVar "lost") (PVar "touched"))) (ELam ((PAs "piece" (PTuple (PVar "d") (PVar "from") (PVar "to")))) (EBlock (DoLet false false (PVar "follows") (EBinOp "||" (EBinOp "==" (EVar "touched") (EVar "from")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "from"))) (EVar "after")))) (DoLet false false (PVar "slipped") (EBinOp "&&" (EVar "follows") (EApp (EVar "canSlip") (EVar "d")))) (DoLet false false (PVar "cut") (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "to"))) (EVar "before")) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EVar "endsEarly") (EVar "d")) (EVar "next"))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "||" (EVar "slipped") (EVar "cut")) (ETuple (EVar "kept") (EBinOp "::" (EVar "piece") (EVar "lost")) (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (ETuple (EBinOp "::" (EVar "piece") (EVar "kept")) (EVar "lost") (ELit (LInt 0))))))))) (DoLet false false (PTuple (PVar "kept") (PVar "lost") PWild) (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (EListLit) (EListLit) (ELit (LInt 0)))) (EFieldAccess (EVar "found") "svParsed"))) (DoExpr (ETuple (EApp (EVar "reverse") (EVar "kept")) (EApp (EVar "reverse") (EVar "lost"))))))
(DTypeSig false "nextLine" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "nextLine" ((PVar "grid") (PTuple (PVar "from") (PVar "to"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "to") (EVar "from")) (EApp (EVar "isBlankLine") (EApp (EApp (EVar "rowAt") (EVar "grid")) (EVar "to")))) (EApp (EApp (EVar "nextLine") (EVar "grid")) (ETuple (EVar "from") (EBinOp "-" (EVar "to") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "canSlip" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "canSlip" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "DLetGroup" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "endsEarly" (TyFun (TyCon "Decl") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsEarly" ((PVar "d") (PVar "next")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DImpl" () true) () (EApp (EVar "not") (EApp (EVar "opensOther") (EVar "next")))) (arm (PRec "DInterface" () true) () (EApp (EVar "not") (EApp (EVar "opensOther") (EVar "next")))) (arm PWild () (EBinOp "||" (EApp (EVar "not") (EApp (EVar "startsWithWord") (EVar "next"))) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "headName") (EVar "next"))) (EApp (EVar "opensOther") (EVar "next"))))))))
(DTypeSig false "opensOther" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensOther" ((PVar "row")) (EBinOp "&&" (EApp (EVar "startsWithWord") (EVar "row")) (EApp (EApp (EVar "any") (ELam ((PVar "w")) (EBinOp "||" (EApp (EVar "isModifier") (EVar "w")) (EApp (EApp (EVar "elem") (EVar "w")) (EVar "declOpeners"))))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "namesIn") (EVar "row"))))))
(DData Private "Standing" () ((variant "Standing" (ConNamed (field "stOut" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "stStubs" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "stUnknown" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "startOf" (TyFun (TyCon "Reading") (TyCon "Standing")))
(DFunDef false "startOf" ((PVar "reading")) (EBlock (DoLet false false (PVar "signed") (EApp (EVar "signaturesOf") (EVar "reading"))) (DoLet false true (PVar "step") (ELam ((PVar "at")) (ELam ((PVar "broken")) (EMatch (EVar "broken") (arm (PCon "Function" (PVar "name") (PVar "line")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")))) (ERecordUpdate (EVar "at") ((fa "stStubs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "line")) (EFieldAccess (EVar "at") "stStubs")))))) (arm (PCon "Function" (PVar "name") PWild) () (ERecordUpdate (EVar "at") ((fa "stUnknown" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "at") "stUnknown")))))) (arm (PCon "Values" (PVar "names")) () (ERecordUpdate (EVar "at") ((fa "stUnknown" (EApp (EApp (EVar "omFromNames") (EVar "names")) (EFieldAccess (EVar "at") "stUnknown")))))) (arm PWild () (EVar "at")))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ERecordCreate "Standing" ((fa "stOut" (EVar "omEmpty")) (fa "stStubs" (EVar "omEmpty")) (fa "stUnknown" (EVar "omEmpty"))))) (EFieldAccess (EVar "reading") "rdBroken")))))
(DTypeSig false "signaturesOf" (TyFun (TyCon "Reading") (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "signaturesOf" ((PVar "reading")) (EBlock (DoLet false true (PVar "bindsPanic") (ELam ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Signature" (PLit (LString "panic"))) () (EVar "True")) (arm (PCon "Clause" (PLit (LString "panic"))) () (EVar "True")) (arm (PCon "Import") () (EApp (EApp (EVar "elem") (ELit (LString "panic"))) (EFieldAccess (EVar "p") "pcWords"))) (arm PWild () (EVar "False"))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (EVar "bindsPanic")) (EFieldAccess (EVar "reading") "rdPieces")) (EApp (EApp (EVar "contains") (ELit (LString "panic"))) (EFieldAccess (EVar "reading") "rdBrokenText"))) (EVar "omEmpty") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Signature" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EFieldAccess (EVar "p") "pcFrom")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "reading") "rdPieces"))))))
(DTypeSig false "settle" (TyFun (TyCon "Reading") (TyFun (TyCon "Standing") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Standing"))))))
(DFunDef false "settle" ((PVar "reading") (PVar "start") (PVar "wrong")) (EBlock (DoLet false false (PVar "pieces") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "reading") "rdPieces"))) (DoLet false false (PVar "signed") (EApp (EVar "signaturesOf") (EVar "reading"))) (DoLet false false (PVar "uses") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "p"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "w")) (EApp (EApp (EApp (EVar "omInsert") (EVar "w")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "w")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EFieldAccess (EVar "p") "pcWords")))) (EVar "omEmpty")) (EApp (EApp (EVar "filter") (EBinOp "<<" (EBinOp "<<" (EVar "not") (EVar "isImport")) (EVar "snd"))) (EApp (EVar "indexed") (EFieldAccess (EVar "reading") "rdPieces"))))) (DoLet false true (PVar "usersOf") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "uses"))))) (DoLet false false (PVar "wrongLines") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "wrong"))) (EVar "omEmpty"))) (DoLet false true (PVar "isWrong") (ELam ((PVar "line")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "wrongLines")))) (DoLet false false (PVar "faulty") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "reading") "rdPieces") (EVar "indexed")) (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "p"))) (EApp (EApp (EVar "any") (EVar "isWrong")) (ERangeList (EFieldAccess (EVar "p") "pcFrom") (EFieldAccess (EVar "p") "pcTo") true))))) (EApp (EVar "map") (EVar "fst")))) (DoLet false true (PVar "go") (ELam ((PVar "at")) (ELam ((PVar "queue")) (EMatch (EVar "queue") (arm (PList) () (EApp (EVar "Some") (EVar "at"))) (arm (PCons (PVar "i") (PVar "rest")) ((GBool (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "at") "stOut")))) (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest"))) (arm (PCons (PVar "i") PWild) ((GBool (EApp (EVar "isRelied") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pieces"))))) (EVar "None")) (arm (PCons (PVar "i") (PVar "rest")) () (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pieces"))) (DoLet false false (PVar "out") (ERecordUpdate (EVar "at") ((fa "stOut" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EFieldAccess (EVar "at") "stOut")))))) (DoLet false true (PVar "forget") (ELam ((PVar "names")) (ELam ((PVar "was")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "was") "stUnknown"))))) (EVar "names"))) (DoExpr (ETuple (ERecordUpdate (EVar "was") ((fa "stUnknown" (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EFieldAccess (EVar "was") "stUnknown"))))) (EApp (EApp (EVar "flatMap") (EVar "usersOf")) (EVar "fresh")))))))) (DoLet false false (PTuple (PVar "now") (PVar "more")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Clause" (PVar "name")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "out") "stUnknown")))))) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "p") "pcFrom")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "out") "stStubs")))) (DoExpr (ETuple (ERecordUpdate (EVar "out") ((fa "stStubs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "line")) (EFieldAccess (EVar "out") "stStubs"))))) (EListLit))))) (arm (PCon "Clause" (PVar "name")) () (EApp (EApp (EVar "forget") (EListLit (EVar "name"))) (EVar "out"))) (arm (PCon "Signature" (PVar "name")) () (EApp (EApp (EVar "forget") (EListLit (EVar "name"))) (EVar "out"))) (arm (PCon "Binds" (PVar "names")) () (EApp (EApp (EVar "forget") (EVar "names")) (EVar "out"))) (arm PWild () (ETuple (EVar "out") (EListLit))))) (DoExpr (EApp (EApp (EVar "go") (EVar "now")) (EBinOp "++" (EVar "more") (EVar "rest")))))))))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "++" (EVar "faulty") (EApp (EApp (EVar "flatMap") (EVar "usersOf")) (EApp (EVar "omKeys") (EFieldAccess (EVar "start") "stUnknown"))))) (EApp (EVar "flatMap") (ELam ((PVar "at")) (EMatch (EApp (EApp (EApp (EApp (EVar "circular") (EVar "reading")) (EVar "signed")) (EVar "usersOf")) (EVar "at")) (arm (PList) () (EApp (EVar "Some") (EVar "at"))) (arm (PVar "names") () (EBinOp "|>" (EApp (EApp (EVar "go") (EVar "at")) (EApp (EApp (EVar "flatMap") (EVar "usersOf")) (EVar "names"))) (EApp (EVar "flatMap") (ELam ((PVar "now")) (EIf (EApp (EVar "isEmpty") (EApp (EApp (EApp (EApp (EVar "circular") (EVar "reading")) (EVar "signed")) (EVar "usersOf")) (EVar "now"))) (EApp (EVar "Some") (EVar "now")) (EVar "None")))))))))))))
(DTypeSig false "circular" (TyFun (TyCon "Reading") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Standing") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "circular" ((PVar "reading") (PVar "signed") (PVar "usersOf") (PVar "at")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "at") "stStubs")) (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pieces") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "reading") "rdPieces"))) (DoLet false false (PVar "binders") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "p"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EApp (EVar "boundBy") (EVar "p"))))) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "reading") "rdPieces")))) (DoLet false true (PVar "bindersOf") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "binders"))))) (DoLet false true (PVar "reached") (ELam ((PVar "next")) (EApp (EVar "reachedFrom") (ELam ((PVar "i")) (EApp (EVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pieces"))))))) (DoLet false false (PVar "stubs") (EApp (EVar "omKeys") (EFieldAccess (EVar "at") "stStubs"))) (DoLet false false (PVar "used") (EApp (EApp (EVar "reached") (ELam ((PVar "p")) (EApp (EApp (EVar "flatMap") (EVar "bindersOf")) (EFieldAccess (EVar "p") "pcWords")))) (EApp (EApp (EVar "flatMap") (EVar "bindersOf")) (EBinOp "++" (EApp (EVar "namesIn") (EFieldAccess (EVar "reading") "rdBrokenText")) (EVar "stubs"))))) (DoLet false false (PVar "users") (EApp (EApp (EVar "reached") (ELam ((PVar "p")) (EApp (EApp (EVar "flatMap") (EVar "usersOf")) (EApp (EVar "boundBy") (EVar "p"))))) (EApp (EApp (EVar "flatMap") (EVar "usersOf")) (EVar "stubs")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "reading") "rdPieces") (EVar "indexed")) (EApp (EVar "filter") (ELam ((PTuple (PVar "i") PWild)) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "used")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "users")))))) (EApp (EVar "flatMap") (EBinOp "<<" (EVar "boundBy") (EVar "snd")))) (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "at") "stUnknown"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "boundBy" (TyFun (TyCon "Piece") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "boundBy" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Clause" (PVar "name")) () (EListLit (EVar "name"))) (arm (PCon "Binds" (PVar "names")) () (EVar "names")) (arm PWild () (EListLit))))
(DTypeSig false "reachedFrom" (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "reachedFrom" ((PVar "next") (PVar "starts")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "seen")) (ELam ((PVar "queue")) (EMatch (EVar "queue") (arm (PList) () (EVar "seen")) (arm (PCons (PVar "i") (PVar "rest")) ((GBool (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "seen")))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCons (PVar "i") (PVar "rest")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EVar "next") (EVar "i")) (EVar "rest")))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "starts")))))
(DTypeSig false "isRelied" (TyFun (TyCon "Piece") (TyCon "Bool")))
(DFunDef false "isRelied" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Shape") () (EVar "True")) (arm PWild () (EApp (EVar "isImport") (EVar "p")))))
(DTypeSig false "isImport" (TyFun (TyCon "Piece") (TyCon "Bool")))
(DFunDef false "isImport" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Import") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "judgedText" (TyFun (TyCon "Reading") (TyFun (TyCon "Standing") (TyTuple (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "judgedText" ((PVar "reading") (PVar "at")) (EBlock (DoLet false false (PVar "stubs") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "at") "stUnknown"))))) (EApp (EVar "stubsOf") (EVar "at")))) (DoLet false false (PVar "stubbed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "stubs"))) (EVar "omEmpty"))) (DoLet false true (PVar "isGone") (ELam ((PVar "name")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EVar "at") "stOut")) (ELit (LInt 0))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "at") "stUnknown"))))) (DoLet false true (PVar "isOut") (ELam ((PTuple (PVar "i") (PVar "p"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "at") "stOut")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Clause" (PVar "name")) () (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "stubbed")) (EApp (EVar "isGone") (EVar "name")))) (arm (PCon "Signature" (PVar "name")) () (EApp (EVar "isGone") (EVar "name"))) (arm PWild () (EVar "False")))))) (DoLet false false (PVar "ranges") (EBinOp "++" (EFieldAccess (EVar "reading") "rdBrokenLines") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "p"))) (ETuple (EFieldAccess (EVar "p") "pcFrom") (EFieldAccess (EVar "p") "pcTo")))) (EApp (EApp (EVar "filter") (EVar "isOut")) (EApp (EVar "indexed") (EFieldAccess (EVar "reading") "rdPieces")))))) (DoLet false false (PVar "rows") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "reading") "rdRows"))) (DoLet false true (PVar "blank") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EVar "each") (ELam ((PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (ELit (LInt 1))) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "rows")))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (ELit (LString ""))) (EVar "rows")) (ELit LUnit)))) (ERangeList (EVar "from") (EVar "to") true)))) (DoExpr (EApp (EApp (EVar "each") (EVar "blank")) (EVar "ranges"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "name") (PVar "line"))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = panic \"\"")))) (EVar "rows")))) (EVar "stubs"))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EVar "toList") (EVar "rows"))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "intToString") (EVar "snd"))) (EVar "stubs"))) (EVar "omEmpty"))))))
(DTypeSig false "stubsOf" (TyFun (TyCon "Standing") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "stubsOf" ((PVar "at")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "line")) (ETuple (EVar "name") (EVar "line")))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "at") "stStubs"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "at") "stStubs"))))
(DTypeSig false "errorLines" (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "errorLines" ((PCon "Diag" PWild PWild PWild (PVar "at") PWild PWild (PVar "others"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (ELam ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))) (EApp (EVar "toList") (EVar "at")))) (DoExpr (EBinOp "++" (EVar "own") (EMatch (EVar "others") (arm (PCon "AlsoAt" PWild (PVar "more")) () (EApp (EApp (EVar "flatMap") (EVar "errorLines")) (EVar "more"))) (arm PWild () (EListLit)))))))
(DTypeSig false "isErrorOutside" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Diag") (TyCon "Bool"))))
(DFunDef false "isErrorOutside" ((PVar "stubs") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PVar "at") PWild PWild PWild))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sev") (EVar "SevError")) (EApp (EVar "isSome") (EVar "at"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "line")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "stubs")))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "errorLines") (EVar "d")))))))
(DTypeSig false "codeOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "DiagCode"))))
(DFunDef false "codeOf" ((PCon "Diag" PWild (PCon "Coded" (PVar "code")) PWild PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "code")))
(DFunDef false "codeOf" (PWild) (EVar "None"))
(DTypeSig false "isLoadError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLoadError" ((PVar "d")) (EBinOp "==" (EApp (EVar "codeOf") (EVar "d")) (EApp (EVar "Some") (EVar "RModuleLoad"))))
(DTypeSig false "isNameError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameError" ((PVar "d")) (EApp (EApp (EVar "any") (ELam ((PVar "code")) (EBinOp "==" (EApp (EVar "codeKind") (EVar "code")) (EVar "DkResolve")))) (EApp (EVar "codeOf") (EVar "d"))))
(DTypeSig false "namesOneOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Bool")))))
(DFunDef false "namesOneOf" ((PVar "spelled") (PVar "text") (PCon "Diag" PWild PWild (PVar "msg") PWild PWild PWild PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "quoted")) (EMatch (EApp (EVar "namesIn") (EVar "quoted")) (arm (PList) () (EApp (EApp (EVar "contains") (EVar "quoted")) (EVar "text"))) (arm (PVar "parts") () (EApp (EApp (EVar "any") (ELam ((PVar "part")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "plainName") (EVar "part"))) (EVar "spelled")))) (EVar "parts")))))) (EApp (EVar "quotedIn") (EVar "msg"))))
(DTypeSig false "quotedIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "quotedIn" ((PVar "msg")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "msg")) (EVar "indexed")) (EApp (EVar "filter") (ELam ((PTuple (PVar "i") PWild)) (EBinOp "==" (EBinOp "%" (EVar "i") (ELit (LInt 2))) (ELit (LInt 1)))))) (EApp (EVar "map") (EVar "snd"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "word")) (EApp (EVar "toLowerAscii") (EApp (EVar "stringConcat") (EApp (EApp (EVar "split") (ELit (LString "_"))) (EVar "word")))))
(DTypeSig false "isLasting" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLasting" ((PVar "d")) (EApp (EApp (EVar "any") (ELam ((PVar "code")) (EApp (EApp (EVar "elem") (EVar "code")) (EVar "lastingCodes")))) (EApp (EVar "codeOf") (EVar "d"))))
(DTypeSig false "lastingCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "lastingCodes" () (EListLit (EVar "TTypeMismatch") (EVar "TInfiniteType") (EVar "TNotAFunction") (EVar "TPatternArity") (EVar "TMissingField") (EVar "TUnknownField") (EVar "TUnknownRecord") (EVar "TFieldNotInAllCtors") (EVar "TRepeatedField") (EVar "TBangOnBool") (EVar "TBindOutsideDo") (EVar "TDoNotMonad") (EVar "TEffectLeak") (EVar "TAliasArity") (EVar "TTypeTooGeneral") (EVar "TMethodMismatch") (EVar "TConflictingImpl") (EVar "TAbstractField") (EVar "TRecursiveAlias") (EVar "TUpdateMultiCtor") (EVar "TVariantUpdateBase") (EVar "TOrPatternBinderTypes") (EVar "TNonrecValueLet") (EVar "TUnknownCtor") (EVar "TNoImpl") (EVar "TMissingConstraint") (EVar "TIncompleteImpl") (EVar "TMissingSuperImpl")))
(DTypeSig false "namesIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesIn" ((PVar "text")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "text") (EVar "stringToChars")) (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EApp (EVar "isWordChar") (EVar "c")) (EVar "c") (ELit (LChar " ")))))) (EVar "stringFromChars")) (EVar "S.words")))
(DTypeSig false "isWordChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWordChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))))
(DTypeSig false "uniqueWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "uniqueWords" ((PVar "words")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "words")) (EVar "omEmpty"))))
(DTypeSig false "isBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBlankLine" ((PVar "row")) (EBinOp "==" (EApp (EVar "trim") (EVar "row")) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false) (mem "isDigit" false) (mem "isLowerAscii" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "DiagId" true) (mem "Places" true) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "Salvage" true) (mem "failureDiagsOf" false) (mem "failuresIn" false) (mem "parseFailureDiags" false) (mem "salvage" false) (mem "unreadDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Variant" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "head" false) (mem "indexed" false) (mem "reverse" false) (mem "take" false) (mem "takeWhile" false) (mem "sortOn" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "countOccurrences" false) (mem "join" false) (mem "split" false) (mem "startsWith" false) (mem "toLowerAscii" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "DiagKind" true) (mem "codeKind" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DTypeSig true "errorsBeside" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "errorsBeside" ((PVar "judge") (PVar "path") (PVar "src") (PVar "e")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "salvage") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "failuresIn") (EVar "found")) (EVar "e")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "path")) (EVar "src")) (EVar "e"))) (arm (PCon "Some" (PVar "failures")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "failureDiagsOf") (EVar "path")) (EVar "failures")) (EApp (EApp (EVar "unreadDiags") (EVar "path")) (EVar "found"))) (EApp (EApp (EApp (EVar "besideErrors") (EVar "judge")) (EVar "src")) (EVar "found"))))))))
(DData Private "PieceKind" () ((variant "Signature" (ConPos (TyCon "String"))) (variant "Clause" (ConPos (TyCon "String"))) (variant "Binds" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Import" (ConPos)) (variant "Shape" (ConPos)) (variant "Unnamed" (ConPos))) ())
(DData Private "Piece" () ((variant "Piece" (ConNamed (field "pcKind" (TyCon "PieceKind")) (field "pcFrom" (TyCon "Int")) (field "pcTo" (TyCon "Int")) (field "pcWords" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Broken" () ((variant "Function" (ConPos (TyCon "String") (TyCon "Int"))) (variant "Values" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Shapes" (ConPos)) (variant "Sealed" (ConPos))) ())
(DData Private "Reading" () ((variant "Reading" (ConNamed (field "rdRows" (TyApp (TyCon "List") (TyCon "String"))) (field "rdPieces" (TyApp (TyCon "List") (TyCon "Piece"))) (field "rdBroken" (TyApp (TyCon "List") (TyCon "Broken"))) (field "rdBrokenText" (TyCon "String")) (field "rdBrokenLines" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))) ())
(DTypeSig false "besideErrors" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyFun (TyCon "Salvage") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "besideErrors" ((PVar "judge") (PVar "src") (PVar "found")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "readsByLine") (EVar "src"))) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "found") "svParsed"))) (EApp (EVar "isSome") (EFieldAccess (EVar "found") "svUnread"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "reading") (EApp (EApp (EVar "readingOf") (EVar "src")) (EVar "found"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isSealed")) (EFieldAccess (EVar "reading") "rdBroken")) (EListLit) (EBlock (DoLet false false (PVar "spelled") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "reading") "rdBrokenText") (EVar "namesIn")) (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EBinOp "::" (EVar "w") (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EVar "gluedName") (EVar "w"))) (EApp (EVar "gluedConstructors") (EVar "w"))))))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (EApp (EApp (EMethodRef "map") (EVar "unbroken")) (EApp (EVar "S.words") (EFieldAccess (EVar "reading") "rdBrokenText")))))) (EApp (EMethodRef "map") (EVar "plainName"))) (ELam ((PVar "names")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))))) (DoLet false false (PVar "start") (EApp (EVar "startOf") (EVar "reading"))) (DoLet false false (PTuple (PVar "firstText") (PVar "firstStubs")) (EApp (EApp (EVar "judgedText") (EVar "reading")) (EVar "start"))) (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isErrorOutside") (EVar "firstStubs"))) (EApp (EVar "judge") (EVar "firstText")))) (DoExpr (EMatch (ETuple (EApp (EApp (EMethodRef "filter") (EVar "isLoadError")) (EVar "first")) (EApp (EApp (EMethodRef "filter") (EVar "isNameError")) (EVar "first"))) (arm (PTuple (PAs "load" (PCons PWild PWild)) PWild) () (EVar "load")) (arm (PTuple (PList) (PVar "wrong")) () (EBlock (DoLet false true (PVar "isOwed") (ELam ((PVar "d")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "namesOneOf") (EVar "spelled")) (EFieldAccess (EVar "reading") "rdBrokenText")) (EVar "d")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "isShapes")) (EFieldAccess (EVar "reading") "rdBroken")) (EApp (EApp (EDictApp "elem") (EApp (EVar "codeOf") (EVar "d"))) (EListLit (EApp (EVar "Some") (EVar "RUnknownField")) (EApp (EVar "Some") (EVar "RUnknownEffect")))))) (EBinOp "==" (EApp (EVar "codeOf") (EVar "d")) (EApp (EVar "Some") (EVar "ROrphanSignature")))))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isOwed"))) (EVar "wrong"))) (DoExpr (EBinOp "++" (EVar "named") (EApp (EApp (EApp (EApp (EApp (EVar "typeErrors") (EVar "judge")) (EVar "reading")) (EVar "start")) (EVar "first")) (EVar "wrong")))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "typeErrors" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "Reading") (TyFun (TyCon "Standing") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "typeErrors" ((PVar "judge") (PVar "reading") (PVar "start") (PVar "first") (PVar "wrong")) (EIf (EApp (EApp (EDictApp "any") (EVar "isShapes")) (EFieldAccess (EVar "reading") "rdBroken")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "settle") (EVar "reading")) (EVar "start")) (EApp (EApp (EDictApp "flatMap") (EVar "errorLines")) (EVar "wrong"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "settled")) () (EBlock (DoLet false false (PVar "said") (EMatch (EVar "wrong") (arm (PList) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "settled") "stOut")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "settled") "stStubs")) (EApp (EVar "omSize") (EFieldAccess (EVar "start") "stStubs")))))) (EVar "first")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "text") (PVar "stubs")) (EApp (EApp (EVar "judgedText") (EVar "reading")) (EVar "settled"))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "isErrorOutside") (EVar "stubs"))) (EApp (EVar "judge") (EVar "text")))))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "isNameError")) (EVar "said")) (EApp (EApp (EDictApp "any") (EVar "isLoadError")) (EVar "said"))) (EListLit) (EApp (EApp (EMethodRef "filter") (EVar "isLasting")) (EVar "said"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readsByLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "readsByLine" ((PVar "src")) (EBlock (DoLet false true (PVar "count") (ELam ((PVar "mark")) (EApp (EApp (EVar "countOccurrences") (EVar "mark")) (EVar "src")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEven") (EApp (EDictApp "count") (ELit (LString "\"\"\"")))) (EBinOp "==" (EApp (EDictApp "count") (ELit (LString "{-"))) (EApp (EDictApp "count") (ELit (LString "-}"))))) (EBinOp "==" (EApp (EDictApp "count") (ELit (LString "\r"))) (EApp (EDictApp "count") (ELit (LString "\r\n"))))))))
(DTypeSig false "isSealed" (TyFun (TyCon "Broken") (TyCon "Bool")))
(DFunDef false "isSealed" ((PCon "Sealed")) (EVar "True"))
(DFunDef false "isSealed" (PWild) (EVar "False"))
(DTypeSig false "isShapes" (TyFun (TyCon "Broken") (TyCon "Bool")))
(DFunDef false "isShapes" ((PCon "Shapes")) (EVar "True"))
(DFunDef false "isShapes" (PWild) (EVar "False"))
(DTypeSig false "readingOf" (TyFun (TyCon "String") (TyFun (TyCon "Salvage") (TyCon "Reading"))))
(DFunDef false "readingOf" ((PVar "src") (PVar "found")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PVar "grid") (EApp (EVar "arrayFromList") (EVar "rows"))) (DoLet false false (PTuple (PVar "kept") (PVar "lost")) (EApp (EApp (EVar "damaged") (EVar "grid")) (EVar "found"))) (DoLet false false (PVar "ranges") (EApp (EVar "merged") (EBinOp "++" (EFieldAccess (EVar "found") "svBroken") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "from") (PVar "to"))) (ETuple (EVar "from") (EVar "to")))) (EVar "lost"))))) (DoLet false true (PVar "codeOf") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "row"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EApp (EVar "trim") (EVar "row")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (ETuple (EVar "line") (EApp (EApp (EVar "rowAt") (EVar "grid")) (EVar "line"))))) (ERangeList (EVar "from") (EVar "to") true))))) (DoExpr (ERecordCreate "Reading" ((fa "rdRows" (EVar "rows")) (fa "rdPieces" (EApp (EApp (EMethodRef "map") (EApp (EVar "pieceOf") (EVar "grid"))) (EVar "kept"))) (fa "rdBroken" (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EBinOp "<<" (EApp (EMethodRef "map") (EVar "brokenOf")) (EVar "chunksOf")) (EVar "codeOf"))) (EVar "ranges"))) (fa "rdBrokenText" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "flatMap") (EVar "codeOf")) (EVar "ranges"))))) (fa "rdBrokenLines" (EVar "ranges")))))))
(DTypeSig false "merged" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "merged" ((PVar "ranges")) (EApp (EVar "joined") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "ranges"))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "joined" ((PCons (PTuple (PVar "a") (PVar "b")) (PCons (PTuple (PVar "c") (PVar "d")) (PVar "rest")))) (EIf (EBinOp "<=" (EVar "c") (EBinOp "+" (EVar "b") (ELit (LInt 1)))) (EApp (EVar "joined") (EBinOp "::" (ETuple (EVar "a") (EApp (EApp (EMethodRef "max") (EVar "b")) (EVar "d"))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "a") (EVar "b")) (EApp (EVar "joined") (EBinOp "::" (ETuple (EVar "c") (EVar "d")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "joined" ((PVar "ranges")) (EVar "ranges"))
(DTypeSig false "rowAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "rowAt" ((PVar "grid") (PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (ELit (LInt 1))) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "grid")))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "grid")) (ELit (LString ""))))
(DTypeSig false "pieceOf" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")) (TyCon "Piece"))))
(DFunDef false "pieceOf" ((PVar "grid") (PTuple (PVar "d") (PVar "from") (PVar "to"))) (ERecordCreate "Piece" ((fa "pcKind" (EApp (EVar "kindOf") (EVar "d"))) (fa "pcFrom" (EVar "from")) (fa "pcTo" (EVar "to")) (fa "pcWords" (EApp (EVar "uniqueWords") (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "namesIn") (EApp (EVar "rowAt") (EVar "grid")))) (ERangeList (EVar "from") (EVar "to") true)))))))
(DTypeSig false "kindOf" (TyFun (TyCon "Decl") (TyCon "PieceKind")))
(DFunDef false "kindOf" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EApp (EVar "Signature") (EVar "name"))) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EVar "Clause") (EVar "name"))) (arm (PCon "DUse" PWild PWild PWild) () (EVar "Import")) (arm (PCon "DTest" PWild PWild PWild PWild) () (EVar "Unnamed")) (arm (PCon "DProp" PWild PWild PWild PWild PWild) () (EVar "Unnamed")) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "name"))) true)) () (EApp (EVar "Binds") (EListLit (EVar "name")))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EVar "Binds") (EApp (EApp (EMethodRef "map") (ELam ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "binds")))) (arm (PCon "DAttrib" PWild (PVar "inner")) () (EApp (EVar "kindOf") (EVar "inner"))) (arm PWild () (EVar "Shape"))))
(DTypeSig false "startsLower" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsLower" ((PVar "word")) (EApp (EApp (EDictApp "any") (EVar "isLowerAscii")) (EApp (EVar "stringToChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "word")))))
(DTypeSig false "chunksOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "chunksOf" ((PVar "rows")) (EMatch (EApp (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "isBlankLine") (EVar "snd"))) (EVar "rows")) (arm (PList) () (EListLit)) (arm (PCons (PVar "indented") (PVar "rest")) () (EBlock (DoLet false false (PVar "first") (ETuple (EApp (EVar "fst") (EVar "indented")) (EApp (EVar "onMargin") (EApp (EVar "snd") (EVar "indented"))))) (DoLet false false (PVar "own") (EApp (EApp (EVar "takeWhile") (EBinOp "<<" (EBinOp "<<" (EBinOp "<<" (EVar "not") (EVar "atMargin")) (EVar "onMargin")) (EVar "snd"))) (EVar "rest"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "drop") (EApp (EMethodRef "length") (EVar "own"))) (EVar "rest"))) (DoExpr (EMatch (EVar "after") (arm (PCons (PVar "next") (PVar "more")) ((GBool (EApp (EApp (EDictApp "all") (EVar "isModifier")) (EApp (EVar "namesIn") (EApp (EVar "snd") (EVar "first")))))) (EApp (EVar "chunksOf") (EBinOp "::" (ETuple (EApp (EVar "fst") (EVar "first")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "first")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "next")))) (ELit (LString "")))) (EBinOp "++" (EVar "own") (EVar "more"))))) (arm PWild () (EBinOp "::" (EBinOp "::" (EVar "first") (EVar "own")) (EApp (EVar "chunksOf") (EVar "after"))))))))))
(DTypeSig false "onMargin" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "onMargin" ((PVar "row")) (EIf (EApp (EVar "opensOther") (EApp (EVar "S.trimLeft") (EVar "row"))) (EApp (EVar "S.trimLeft") (EVar "row")) (EVar "row")))
(DTypeSig false "atMargin" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "atMargin" ((PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isBlankLine") (EVar "row"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "row")))))
(DTypeSig false "isModifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isModifier" ((PVar "word")) (EApp (EApp (EDictApp "elem") (EVar "word")) (EListLit (ELit (LString "export")) (ELit (LString "public")))))
(DTypeSig false "brokenOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Broken")))
(DFunDef false "brokenOf" ((PVar "rows")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (EVar "fst")) (EApp (EVar "head") (EVar "rows")))) (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EApp (EVar "head") (EVar "rows")))) (DoLet false false (PVar "text") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "rows")))) (DoLet false false (PVar "words") (EApp (EVar "namesIn") (EVar "text"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "dropWhile") (EVar "isModifier")) (EApp (EVar "namesIn") (EVar "first")))) (DoLet false false (PVar "opener") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EVar "head") (EVar "opened")))) (DoLet false false (PVar "inHead") (EApp (EApp (EVar "dropWhile") (EVar "isModifier")) (EApp (EVar "namesIn") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString "="))) (EVar "first"))))))) (DoLet false false (PVar "named") (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "startsLower") (EVar "name"))) (EApp (EApp (EVar "contains") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "opener"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " "))))))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "opened"))))) (DoLet false false (PVar "titled") (EBinOp "&&" (EVar "named") (EApp (EApp (EDictApp "all") (EVar "startsLower")) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "drop") (ELit (LInt 2))) (EVar "inHead")))))) (DoLet false true (PVar "shapes") (ELam ((PVar "isRead")) (EIf (EVar "isRead") (EVar "Shapes") (EVar "Sealed")))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "opener") (ELit (LString ""))) (EApp (EVar "startsWithWord") (EVar "first"))) (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "first"))) (EVar "Sealed") (EIf (EApp (EVar "not") (EApp (EVar "startsWithWord") (EVar "first"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "w")) (EApp (EApp (EDictApp "elem") (EVar "w")) (EVar "declOpeners")))) (EVar "opened")) (EVar "Sealed") (EApp (EVar "Values") (EVar "words"))) (EIf (EBinOp "==" (EVar "opener") (ELit (LString "import"))) (EApp (EVar "shapes") (EApp (EVar "listsItsNames") (EVar "text"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "opener")) (EListLit (ELit (LString "impl")) (ELit (LString "instance")) (ELit (LString "derive")))) (EVar "Shapes") (EIf (EApp (EApp (EDictApp "elem") (EVar "opener")) (EListLit (ELit (LString "interface")) (ELit (LString "class")) (ELit (LString "trait")))) (EApp (EVar "shapes") (EBinOp "&&" (EVar "titled") (EApp (EApp (EVar "readsAsInterface") (EVar "first")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "rows")))))) (EIf (EApp (EApp (EDictApp "elem") (EVar "opener")) (EListLit (ELit (LString "data")) (ELit (LString "newtype")) (ELit (LString "record")))) (EApp (EVar "shapes") (EBinOp "&&" (EVar "titled") (EApp (EVar "readsAsData") (EVar "text")))) (EIf (EApp (EApp (EDictApp "elem") (EVar "opener")) (EListLit (ELit (LString "type")) (ELit (LString "effect")))) (EApp (EVar "shapes") (EBinOp "&&" (EVar "titled") (EBinOp "||" (EBinOp "==" (EVar "opener") (ELit (LString "effect"))) (EApp (EApp (EVar "contains") (ELit (LString "="))) (EVar "text"))))) (EIf (EApp (EApp (EDictApp "elem") (EVar "opener")) (EBinOp "++" (EListLit (ELit (LString "test")) (ELit (LString "prop"))) (EVar "innerOpeners"))) (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "opened"))) (EBinOp "&&" (EBinOp "==" (EVar "opener") (ELit (LString "let"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "="))) (EVar "first"))))) (EVar "Sealed") (EApp (EVar "Values") (EVar "words"))) (EIf (EApp (EVar "not") (EApp (EVar "startsLower") (EVar "opener"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "=>"))) (EVar "first")) (EApp (EVar "Values") (EVar "words")) (EVar "Sealed")) (EMatch (ETuple (EApp (EVar "headName") (EVar "first")) (EApp (EVar "afterBlank") (EVar "rows"))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "shapes") (EBinOp "&&" (EBinOp "/=" (EVar "opener") (ELit (LString "extern"))) (EApp (EApp (EApp (EVar "startsWithName") (EVar "opener")) (EVar "first")) (EVar "text"))))) (arm PWild ((GBool (EBinOp "||" (EVar "named") (EApp (EVar "isSome") (EApp (EVar "gluedName") (EVar "opener")))))) (EVar "Shapes")) (arm (PTuple (PCon "Some" (PVar "name")) (PList)) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "hasWord") (ELit (LString "where"))) (EVar "first"))))) (EApp (EApp (EVar "Function") (EVar "name")) (EVar "line"))) (arm PWild () (EVar "Shapes")))))))))))))))
(DTypeSig false "gluedName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "gluedName" ((PVar "word")) (EBlock (DoLet false true (PVar "rest") (ELam ((PVar "opener")) (EApp (EApp (EVar "S.drop") (EApp (EVar "S.length") (EVar "opener"))) (EVar "word")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EVar "declOpeners") (EListLit (ELit (LString "export")) (ELit (LString "public")))) (EApp (EMethodRef "filter") (ELam ((PVar "opener")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "opener")) (EVar "word")) (EBinOp "/=" (EApp (EVar "rest") (EVar "opener")) (ELit (LString ""))))))) (EApp (EMethodRef "map") (EVar "rest"))) (EVar "head")))))
(DTypeSig false "gluedConstructors" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gluedConstructors" ((PVar "word")) (EIf (EBinOp "||" (EBinOp "==" (EVar "word") (ELit (LString ""))) (EApp (EVar "startsLower") (EVar "word"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "S.take") (EVar "n")) (EVar "word")))) (ERangeList (ELit (LInt 1)) (EBinOp "-" (EApp (EVar "S.length") (EVar "word")) (ELit (LInt 1))) true)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unbroken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unbroken" ((PVar "text")) (EApp (EVar "stringConcat") (EApp (EVar "namesIn") (EVar "text"))))
(DTypeSig false "declOpeners" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "declOpeners" () (EListLit (ELit (LString "import")) (ELit (LString "data")) (ELit (LString "type")) (ELit (LString "newtype")) (ELit (LString "record")) (ELit (LString "effect")) (ELit (LString "extern")) (ELit (LString "interface")) (ELit (LString "class")) (ELit (LString "trait")) (ELit (LString "impl")) (ELit (LString "instance")) (ELit (LString "derive")) (ELit (LString "test")) (ELit (LString "prop"))))
(DTypeSig false "innerOpeners" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "innerOpeners" () (EListLit (ELit (LString "let")) (ELit (LString "if")) (ELit (LString "then")) (ELit (LString "else")) (ELit (LString "match")) (ELit (LString "do")) (ELit (LString "where")) (ELit (LString "in"))))
(DTypeSig false "startsWithWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithWord" ((PVar "row")) (EApp (EApp (EDictApp "any") (EVar "isWordChar")) (EApp (EVar "stringToChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "row")))))
(DTypeSig false "hasWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasWord" ((PVar "word") (PVar "row")) (EApp (EApp (EDictApp "elem") (EVar "word")) (EApp (EVar "namesIn") (EVar "row"))))
(DTypeSig false "headName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headName" ((PVar "row")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "row"))) (DoLet false false (PVar "words") (EApp (EApp (EVar "dropWhile") (ELam ((PVar "w")) (EBinOp "||" (EApp (EVar "isModifier") (EVar "w")) (EBinOp "==" (EVar "w") (ELit (LString "extern")))))) (EApp (EVar "namesIn") (EVar "row")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (ELit (LInt 0))) (ELit (LInt 0)))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "words"))) (ELam ((PVar "name")) (ELet false (PVar "before") (EApp (EVar "namesIn") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "end")) (EVar "row"))) (EApp (EApp (EVar "$core.andThen") (EApp (EDictApp "guard") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "startsLower") (EVar "name")) (EApp (EApp (EVar "contains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "end")) (EVar "row")))) (ELit (LString " "))))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "w")) (EBinOp "||" (EApp (EApp (EDictApp "elem") (EVar "w")) (EVar "declOpeners")) (EApp (EApp (EDictApp "elem") (EVar "w")) (EVar "innerOpeners"))))) (EVar "before")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isCutName")) (EVar "before")))))) (ELam (PWild) (EApp (EVar "Some") (EVar "name"))))))))))))
(DTypeSig false "isCutName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCutName" ((PVar "word")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "word"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 1))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "0"))) (EVar "word")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "e")))) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))) (EVar "chars"))))))
(DTypeSig false "startsWithName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "startsWithName" ((PVar "name") (PVar "row") (PVar "text")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EApp (EApp (EVar "S.splitOnce") (EVar "name")) (EVar "row")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "after")) (EApp (EVar "not") (EApp (EVar "isBlankLine") (EVar "after")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "text")))) (EListLit (ELit (LString ".*")) (ELit (LString "(..)")))))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "w")) (EApp (EApp (EDictApp "elem") (EVar "w")) (EVar "declOpeners")))) (EApp (EVar "namesIn") (EVar "after"))))))))
(DTypeSig false "headEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "headEnd" ((PVar "chars") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars"))) (DoLet false false (PVar "next") (EIf (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar " ")))) (DoLet false false (PVar "isPair") (EBinOp "==" (EVar "next") (EVar "c"))) (DoLet false false (PVar "isMark") (EBinOp "&&" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EBinOp "==" (EVar "c") (ELit (LChar ":")))) (EBinOp "==" (EVar "c") (ELit (LChar "|")))) (EBinOp "||" (EBinOp "==" (EVar "next") (ELit (LChar " "))) (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar " "))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "isMark")) (EApp (EVar "not") (EVar "isPair"))) (EBinOp "/=" (EVar "next") (ELit (LChar ">")))) (EApp (EVar "Some") (EVar "i")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar ":"))) (EVar "isPair")) (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isWordChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ","))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "==" (EVar "c") (ELit (LChar "@")))))) (EApp (EApp (EApp (EVar "headEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "None")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "listsItsNames" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "listsItsNames" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "{"))) (EApp (EApp (EApp (EVar "S.replaceAll") (ELit (LString "("))) (ELit (LString "{"))) (EVar "text"))) (arm (PList (PVar "path")) () (EMatch (EApp (EVar "reverse") (EApp (EVar "S.words") (EVar "path"))) (arm (PCons (PVar "alias") (PCons (PLit (LString "as")) PWild)) () (EApp (EVar "isName") (EVar "alias"))) (arm (PVar "words") () (EApp (EVar "namesModule") (EVar "words"))))) (arm (PList (PVar "path") (PVar "taken")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString "}"))) (EApp (EApp (EApp (EVar "S.replaceAll") (ELit (LString ")"))) (ELit (LString "}"))) (EVar "taken"))) (arm (PList (PVar "names") PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "namesModule") (EApp (EVar "reverse") (EApp (EVar "S.words") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "S.stripSuffix") (ELit (LString "."))) (EVar "path")))))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "*"))) (EVar "text")))) (EApp (EApp (EDictApp "any") (EBinOp "<<" (EVar "not") (EVar "isBlankLine"))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "names")))) (EApp (EApp (EDictApp "all") (EBinOp "<<" (EVar "isOneName") (EVar "namesIn"))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "names")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isNameMark")) (EApp (EVar "stringToChars") (EVar "names")))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "namesModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "namesModule" ((PList)) (EVar "False"))
(DFunDef false "namesModule" ((PCons (PVar "path") (PVar "before"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isImportWord") (EVar "path"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "w")) (EBinOp "||" (EApp (EVar "isModifier") (EVar "w")) (EApp (EVar "isImportWord") (EVar "w"))))) (EVar "before"))) (EApp (EApp (EDictApp "all") (EVar "isName")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path")))))
(DTypeSig false "isImportWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportWord" ((PVar "word")) (EApp (EApp (EDictApp "elem") (EVar "word")) (EListLit (ELit (LString "import")) (ELit (LString "qualified")))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "text")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "namesIn") (EVar "text")) (EListLit (EVar "text"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "text")) (EVar "innerOpeners")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isDigit")) (EApp (EVar "stringToChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "text")))))))
(DTypeSig false "isOneName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isOneName" ((PList)) (EVar "True"))
(DFunDef false "isOneName" ((PList (PVar "name"))) (EApp (EVar "isName") (EVar "name")))
(DFunDef false "isOneName" ((PList (PVar "name") (PLit (LString "as")) (PVar "alias"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isName") (EVar "name")) (EApp (EVar "isName") (EVar "alias"))) (EBinOp "==" (EApp (EVar "startsLower") (EVar "name")) (EApp (EVar "startsLower") (EVar "alias")))))
(DFunDef false "isOneName" (PWild) (EVar "False"))
(DTypeSig false "isNameMark" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isNameMark" ((PVar "c")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isWordChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar ",")))) (EBinOp "==" (EVar "c") (ELit (LChar "\n"))))))
(DTypeSig false "readsAsData" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "readsAsData" ((PVar "text")) (EMatch (EApp (EApp (EVar "S.splitOnce") (ELit (LString "="))) (EVar "text")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple PWild (PVar "after"))) () (EBlock (DoLet false false (PVar "alternatives") (EApp (EApp (EVar "split") (ELit (LString "|"))) (EVar "after"))) (DoLet false false (PVar "written") (EMatch (EVar "alternatives") (arm (PCons (PVar "first") (PAs "rest" (PCons PWild PWild))) ((GBool (EApp (EVar "isBlankLine") (EVar "first")))) (EVar "rest")) (arm PWild () (EVar "alternatives")))) (DoExpr (EBinOp "&&" (EApp (EVar "balanced") (EVar "text")) (EApp (EApp (EDictApp "all") (ELam ((PVar "alt")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "{"))) (EApp (EVar "trim") (EVar "alt"))) (EApp (EApp (EDictApp "any") (EBinOp "<<" (EVar "not") (EVar "startsLower"))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "namesIn") (EVar "alt"))))))) (EVar "written"))))))))
(DTypeSig false "balanced" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "balanced" ((PVar "text")) (EBlock (DoLet false true (PVar "count") (ELam ((PVar "mark")) (EApp (EApp (EVar "countOccurrences") (EVar "mark")) (EVar "text")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EDictApp "count") (ELit (LString "("))) (EApp (EDictApp "count") (ELit (LString ")")))) (EBinOp "==" (EApp (EDictApp "count") (ELit (LString "{"))) (EApp (EDictApp "count") (ELit (LString "}"))))) (EBinOp "==" (EApp (EDictApp "count") (ELit (LString "["))) (EApp (EDictApp "count") (ELit (LString "]"))))) (EApp (EVar "isEven") (EApp (EDictApp "count") (ELit (LString "\""))))))))
(DTypeSig false "readsAsInterface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "readsAsInterface" ((PVar "first") (PVar "body")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isBlankLine"))) (EVar "body"))) (DoLet false false (PVar "margin") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (EVar "indentOf")) (EApp (EVar "head") (EVar "rows")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "hasWord") (ELit (LString "where"))) (EVar "first")) (EApp (EApp (EDictApp "all") (ELam ((PVar "row")) (EBinOp "||" (EBinOp ">" (EApp (EVar "indentOf") (EVar "row")) (EVar "margin")) (EApp (EVar "isSome") (EApp (EVar "headName") (EApp (EVar "S.trimLeft") (EVar "row"))))))) (EVar "rows"))))))
(DTypeSig false "indentOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "indentOf" ((PVar "row")) (EBinOp "-" (EApp (EVar "S.length") (EVar "row")) (EApp (EVar "S.length") (EApp (EVar "S.trimLeft") (EVar "row")))))
(DTypeSig false "afterBlank" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "afterBlank" ((PCons (PTuple PWild (PVar "a")) (PAs "rest" (PCons (PTuple PWild (PVar "b")) PWild)))) (EIf (EBinOp "&&" (EApp (EVar "isBlankLine") (EVar "a")) (EApp (EVar "not") (EApp (EVar "isBlankLine") (EVar "b")))) (EBinOp "++" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "namesIn") (EVar "b"))) (EApp (EVar "afterBlank") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "afterBlank") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "afterBlank" (PWild) (EListLit))
(DTypeSig false "damaged" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Salvage") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "damaged" ((PVar "grid") (PVar "found")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "intToString") (EApp (EVar "nextLine") (EVar "grid")))) (EFieldAccess (EVar "found") "svBroken"))) (EVar "omEmpty"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "from") PWild)) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EBinOp "-" (EVar "from") (ELit (LInt 1))))) (EApp (EApp (EVar "rowAt") (EVar "grid")) (EVar "from"))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "found") "svBroken"))) (DoLet false true (PVar "step") (ELam ((PTuple (PVar "kept") (PVar "lost") (PVar "touched"))) (ELam ((PAs "piece" (PTuple (PVar "d") (PVar "from") (PVar "to")))) (EBlock (DoLet false false (PVar "follows") (EBinOp "||" (EBinOp "==" (EVar "touched") (EVar "from")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "from"))) (EVar "after")))) (DoLet false false (PVar "slipped") (EBinOp "&&" (EVar "follows") (EApp (EVar "canSlip") (EVar "d")))) (DoLet false false (PVar "cut") (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "to"))) (EVar "before")) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EVar "endsEarly") (EVar "d")) (EVar "next"))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "||" (EVar "slipped") (EVar "cut")) (ETuple (EVar "kept") (EBinOp "::" (EVar "piece") (EVar "lost")) (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (ETuple (EBinOp "::" (EVar "piece") (EVar "kept")) (EVar "lost") (ELit (LInt 0))))))))) (DoLet false false (PTuple (PVar "kept") (PVar "lost") PWild) (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (EListLit) (EListLit) (ELit (LInt 0)))) (EFieldAccess (EVar "found") "svParsed"))) (DoExpr (ETuple (EApp (EVar "reverse") (EVar "kept")) (EApp (EVar "reverse") (EVar "lost"))))))
(DTypeSig false "nextLine" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "nextLine" ((PVar "grid") (PTuple (PVar "from") (PVar "to"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "to") (EVar "from")) (EApp (EVar "isBlankLine") (EApp (EApp (EVar "rowAt") (EVar "grid")) (EVar "to")))) (EApp (EApp (EVar "nextLine") (EVar "grid")) (ETuple (EVar "from") (EBinOp "-" (EVar "to") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "canSlip" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "canSlip" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "DLetGroup" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "endsEarly" (TyFun (TyCon "Decl") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsEarly" ((PVar "d") (PVar "next")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DImpl" () true) () (EApp (EVar "not") (EApp (EVar "opensOther") (EVar "next")))) (arm (PRec "DInterface" () true) () (EApp (EVar "not") (EApp (EVar "opensOther") (EVar "next")))) (arm PWild () (EBinOp "||" (EApp (EVar "not") (EApp (EVar "startsWithWord") (EVar "next"))) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "headName") (EVar "next"))) (EApp (EVar "opensOther") (EVar "next"))))))))
(DTypeSig false "opensOther" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensOther" ((PVar "row")) (EBinOp "&&" (EApp (EVar "startsWithWord") (EVar "row")) (EApp (EApp (EDictApp "any") (ELam ((PVar "w")) (EBinOp "||" (EApp (EVar "isModifier") (EVar "w")) (EApp (EApp (EDictApp "elem") (EVar "w")) (EVar "declOpeners"))))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "namesIn") (EVar "row"))))))
(DData Private "Standing" () ((variant "Standing" (ConNamed (field "stOut" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "stStubs" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "stUnknown" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "startOf" (TyFun (TyCon "Reading") (TyCon "Standing")))
(DFunDef false "startOf" ((PVar "reading")) (EBlock (DoLet false false (PVar "signed") (EApp (EVar "signaturesOf") (EVar "reading"))) (DoLet false true (PVar "step") (ELam ((PVar "at")) (ELam ((PVar "broken")) (EMatch (EVar "broken") (arm (PCon "Function" (PVar "name") (PVar "line")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")))) (ERecordUpdate (EVar "at") ((fa "stStubs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "line")) (EFieldAccess (EVar "at") "stStubs")))))) (arm (PCon "Function" (PVar "name") PWild) () (ERecordUpdate (EVar "at") ((fa "stUnknown" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "at") "stUnknown")))))) (arm (PCon "Values" (PVar "names")) () (ERecordUpdate (EVar "at") ((fa "stUnknown" (EApp (EApp (EVar "omFromNames") (EVar "names")) (EFieldAccess (EVar "at") "stUnknown")))))) (arm PWild () (EVar "at")))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ERecordCreate "Standing" ((fa "stOut" (EVar "omEmpty")) (fa "stStubs" (EVar "omEmpty")) (fa "stUnknown" (EVar "omEmpty"))))) (EFieldAccess (EVar "reading") "rdBroken")))))
(DTypeSig false "signaturesOf" (TyFun (TyCon "Reading") (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "signaturesOf" ((PVar "reading")) (EBlock (DoLet false true (PVar "bindsPanic") (ELam ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Signature" (PLit (LString "panic"))) () (EVar "True")) (arm (PCon "Clause" (PLit (LString "panic"))) () (EVar "True")) (arm (PCon "Import") () (EApp (EApp (EDictApp "elem") (ELit (LString "panic"))) (EFieldAccess (EVar "p") "pcWords"))) (arm PWild () (EVar "False"))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "bindsPanic")) (EFieldAccess (EVar "reading") "rdPieces")) (EApp (EApp (EVar "contains") (ELit (LString "panic"))) (EFieldAccess (EVar "reading") "rdBrokenText"))) (EVar "omEmpty") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Signature" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EFieldAccess (EVar "p") "pcFrom")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "reading") "rdPieces"))))))
(DTypeSig false "settle" (TyFun (TyCon "Reading") (TyFun (TyCon "Standing") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Standing"))))))
(DFunDef false "settle" ((PVar "reading") (PVar "start") (PVar "wrong")) (EBlock (DoLet false false (PVar "pieces") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "reading") "rdPieces"))) (DoLet false false (PVar "signed") (EApp (EVar "signaturesOf") (EVar "reading"))) (DoLet false false (PVar "uses") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "p"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "w")) (EApp (EApp (EApp (EVar "omInsert") (EVar "w")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "w")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EFieldAccess (EVar "p") "pcWords")))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EBinOp "<<" (EVar "not") (EVar "isImport")) (EVar "snd"))) (EApp (EVar "indexed") (EFieldAccess (EVar "reading") "rdPieces"))))) (DoLet false true (PVar "usersOf") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "uses"))))) (DoLet false false (PVar "wrongLines") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "wrong"))) (EVar "omEmpty"))) (DoLet false true (PVar "isWrong") (ELam ((PVar "line")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "wrongLines")))) (DoLet false false (PVar "faulty") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "reading") "rdPieces") (EVar "indexed")) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "p"))) (EApp (EApp (EDictApp "any") (EVar "isWrong")) (ERangeList (EFieldAccess (EVar "p") "pcFrom") (EFieldAccess (EVar "p") "pcTo") true))))) (EApp (EMethodRef "map") (EVar "fst")))) (DoLet false true (PVar "go") (ELam ((PVar "at")) (ELam ((PVar "queue")) (EMatch (EVar "queue") (arm (PList) () (EApp (EVar "Some") (EVar "at"))) (arm (PCons (PVar "i") (PVar "rest")) ((GBool (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "at") "stOut")))) (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest"))) (arm (PCons (PVar "i") PWild) ((GBool (EApp (EVar "isRelied") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pieces"))))) (EVar "None")) (arm (PCons (PVar "i") (PVar "rest")) () (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pieces"))) (DoLet false false (PVar "out") (ERecordUpdate (EVar "at") ((fa "stOut" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EFieldAccess (EVar "at") "stOut")))))) (DoLet false true (PVar "forget") (ELam ((PVar "names")) (ELam ((PVar "was")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "was") "stUnknown"))))) (EVar "names"))) (DoExpr (ETuple (ERecordUpdate (EVar "was") ((fa "stUnknown" (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EFieldAccess (EVar "was") "stUnknown"))))) (EApp (EApp (EDictApp "flatMap") (EVar "usersOf")) (EVar "fresh")))))))) (DoLet false false (PTuple (PVar "now") (PVar "more")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Clause" (PVar "name")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "out") "stUnknown")))))) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "p") "pcFrom")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "out") "stStubs")))) (DoExpr (ETuple (ERecordUpdate (EVar "out") ((fa "stStubs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "line")) (EFieldAccess (EVar "out") "stStubs"))))) (EListLit))))) (arm (PCon "Clause" (PVar "name")) () (EApp (EApp (EVar "forget") (EListLit (EVar "name"))) (EVar "out"))) (arm (PCon "Signature" (PVar "name")) () (EApp (EApp (EVar "forget") (EListLit (EVar "name"))) (EVar "out"))) (arm (PCon "Binds" (PVar "names")) () (EApp (EApp (EVar "forget") (EVar "names")) (EVar "out"))) (arm PWild () (ETuple (EVar "out") (EListLit))))) (DoExpr (EApp (EApp (EVar "go") (EVar "now")) (EBinOp "++" (EVar "more") (EVar "rest")))))))))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "++" (EVar "faulty") (EApp (EApp (EDictApp "flatMap") (EVar "usersOf")) (EApp (EVar "omKeys") (EFieldAccess (EVar "start") "stUnknown"))))) (EApp (EDictApp "flatMap") (ELam ((PVar "at")) (EMatch (EApp (EApp (EApp (EApp (EVar "circular") (EVar "reading")) (EVar "signed")) (EVar "usersOf")) (EVar "at")) (arm (PList) () (EApp (EVar "Some") (EVar "at"))) (arm (PVar "names") () (EBinOp "|>" (EApp (EApp (EVar "go") (EVar "at")) (EApp (EApp (EDictApp "flatMap") (EVar "usersOf")) (EVar "names"))) (EApp (EDictApp "flatMap") (ELam ((PVar "now")) (EIf (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EApp (EVar "circular") (EVar "reading")) (EVar "signed")) (EVar "usersOf")) (EVar "now"))) (EApp (EVar "Some") (EVar "now")) (EVar "None")))))))))))))
(DTypeSig false "circular" (TyFun (TyCon "Reading") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Standing") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "circular" ((PVar "reading") (PVar "signed") (PVar "usersOf") (PVar "at")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "at") "stStubs")) (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pieces") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "reading") "rdPieces"))) (DoLet false false (PVar "binders") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "p"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EApp (EVar "boundBy") (EVar "p"))))) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "reading") "rdPieces")))) (DoLet false true (PVar "bindersOf") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "binders"))))) (DoLet false true (PVar "reached") (ELam ((PVar "next")) (EApp (EVar "reachedFrom") (ELam ((PVar "i")) (EApp (EVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pieces"))))))) (DoLet false false (PVar "stubs") (EApp (EVar "omKeys") (EFieldAccess (EVar "at") "stStubs"))) (DoLet false false (PVar "used") (EApp (EApp (EVar "reached") (ELam ((PVar "p")) (EApp (EApp (EDictApp "flatMap") (EVar "bindersOf")) (EFieldAccess (EVar "p") "pcWords")))) (EApp (EApp (EDictApp "flatMap") (EVar "bindersOf")) (EBinOp "++" (EApp (EVar "namesIn") (EFieldAccess (EVar "reading") "rdBrokenText")) (EVar "stubs"))))) (DoLet false false (PVar "users") (EApp (EApp (EVar "reached") (ELam ((PVar "p")) (EApp (EApp (EDictApp "flatMap") (EVar "usersOf")) (EApp (EVar "boundBy") (EVar "p"))))) (EApp (EApp (EDictApp "flatMap") (EVar "usersOf")) (EVar "stubs")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "reading") "rdPieces") (EVar "indexed")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "i") PWild)) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "used")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "users")))))) (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "boundBy") (EVar "snd")))) (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "at") "stUnknown"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "boundBy" (TyFun (TyCon "Piece") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "boundBy" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Clause" (PVar "name")) () (EListLit (EVar "name"))) (arm (PCon "Binds" (PVar "names")) () (EVar "names")) (arm PWild () (EListLit))))
(DTypeSig false "reachedFrom" (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "reachedFrom" ((PVar "next") (PVar "starts")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "seen")) (ELam ((PVar "queue")) (EMatch (EVar "queue") (arm (PList) () (EVar "seen")) (arm (PCons (PVar "i") (PVar "rest")) ((GBool (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "seen")))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCons (PVar "i") (PVar "rest")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EVar "next") (EVar "i")) (EVar "rest")))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "starts")))))
(DTypeSig false "isRelied" (TyFun (TyCon "Piece") (TyCon "Bool")))
(DFunDef false "isRelied" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Shape") () (EVar "True")) (arm PWild () (EApp (EVar "isImport") (EVar "p")))))
(DTypeSig false "isImport" (TyFun (TyCon "Piece") (TyCon "Bool")))
(DFunDef false "isImport" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Import") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "judgedText" (TyFun (TyCon "Reading") (TyFun (TyCon "Standing") (TyTuple (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "judgedText" ((PVar "reading") (PVar "at")) (EBlock (DoLet false false (PVar "stubs") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "at") "stUnknown"))))) (EApp (EVar "stubsOf") (EVar "at")))) (DoLet false false (PVar "stubbed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "stubs"))) (EVar "omEmpty"))) (DoLet false true (PVar "isGone") (ELam ((PVar "name")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EVar "at") "stOut")) (ELit (LInt 0))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "at") "stUnknown"))))) (DoLet false true (PVar "isOut") (ELam ((PTuple (PVar "i") (PVar "p"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "at") "stOut")) (EMatch (EFieldAccess (EVar "p") "pcKind") (arm (PCon "Clause" (PVar "name")) () (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "stubbed")) (EApp (EVar "isGone") (EVar "name")))) (arm (PCon "Signature" (PVar "name")) () (EApp (EVar "isGone") (EVar "name"))) (arm PWild () (EVar "False")))))) (DoLet false false (PVar "ranges") (EBinOp "++" (EFieldAccess (EVar "reading") "rdBrokenLines") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "p"))) (ETuple (EFieldAccess (EVar "p") "pcFrom") (EFieldAccess (EVar "p") "pcTo")))) (EApp (EApp (EMethodRef "filter") (EVar "isOut")) (EApp (EVar "indexed") (EFieldAccess (EVar "reading") "rdPieces")))))) (DoLet false false (PVar "rows") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "reading") "rdRows"))) (DoLet false true (PVar "blank") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (ELit (LInt 1))) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "rows")))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (ELit (LString ""))) (EVar "rows")) (ELit LUnit)))) (ERangeList (EVar "from") (EVar "to") true)))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "blank")) (EVar "ranges"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "name") (PVar "line"))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = panic \"\"")))) (EVar "rows")))) (EVar "stubs"))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EMethodRef "toList") (EVar "rows"))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "intToString") (EVar "snd"))) (EVar "stubs"))) (EVar "omEmpty"))))))
(DTypeSig false "stubsOf" (TyFun (TyCon "Standing") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "stubsOf" ((PVar "at")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (ETuple (EVar "name") (EVar "line")))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "at") "stStubs"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "at") "stStubs"))))
(DTypeSig false "errorLines" (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "errorLines" ((PCon "Diag" PWild PWild PWild (PVar "at") PWild PWild (PVar "others"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))) (EApp (EMethodRef "toList") (EVar "at")))) (DoExpr (EBinOp "++" (EVar "own") (EMatch (EVar "others") (arm (PCon "AlsoAt" PWild (PVar "more")) () (EApp (EApp (EDictApp "flatMap") (EVar "errorLines")) (EVar "more"))) (arm PWild () (EListLit)))))))
(DTypeSig false "isErrorOutside" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Diag") (TyCon "Bool"))))
(DFunDef false "isErrorOutside" ((PVar "stubs") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PVar "at") PWild PWild PWild))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sev") (EVar "SevError")) (EApp (EVar "isSome") (EVar "at"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "line")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "stubs")))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "errorLines") (EVar "d")))))))
(DTypeSig false "codeOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "DiagCode"))))
(DFunDef false "codeOf" ((PCon "Diag" PWild (PCon "Coded" (PVar "code")) PWild PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "code")))
(DFunDef false "codeOf" (PWild) (EVar "None"))
(DTypeSig false "isLoadError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLoadError" ((PVar "d")) (EBinOp "==" (EApp (EVar "codeOf") (EVar "d")) (EApp (EVar "Some") (EVar "RModuleLoad"))))
(DTypeSig false "isNameError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameError" ((PVar "d")) (EApp (EApp (EDictApp "any") (ELam ((PVar "code")) (EBinOp "==" (EApp (EVar "codeKind") (EVar "code")) (EVar "DkResolve")))) (EApp (EVar "codeOf") (EVar "d"))))
(DTypeSig false "namesOneOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Bool")))))
(DFunDef false "namesOneOf" ((PVar "spelled") (PVar "text") (PCon "Diag" PWild PWild (PVar "msg") PWild PWild PWild PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "quoted")) (EMatch (EApp (EVar "namesIn") (EVar "quoted")) (arm (PList) () (EApp (EApp (EVar "contains") (EVar "quoted")) (EVar "text"))) (arm (PVar "parts") () (EApp (EApp (EDictApp "any") (ELam ((PVar "part")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "plainName") (EVar "part"))) (EVar "spelled")))) (EVar "parts")))))) (EApp (EVar "quotedIn") (EVar "msg"))))
(DTypeSig false "quotedIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "quotedIn" ((PVar "msg")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "msg")) (EVar "indexed")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "i") PWild)) (EBinOp "==" (EBinOp "%" (EVar "i") (ELit (LInt 2))) (ELit (LInt 1)))))) (EApp (EMethodRef "map") (EVar "snd"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "word")) (EApp (EVar "toLowerAscii") (EApp (EVar "stringConcat") (EApp (EApp (EVar "split") (ELit (LString "_"))) (EVar "word")))))
(DTypeSig false "isLasting" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLasting" ((PVar "d")) (EApp (EApp (EDictApp "any") (ELam ((PVar "code")) (EApp (EApp (EDictApp "elem") (EVar "code")) (EVar "lastingCodes")))) (EApp (EVar "codeOf") (EVar "d"))))
(DTypeSig false "lastingCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "lastingCodes" () (EListLit (EVar "TTypeMismatch") (EVar "TInfiniteType") (EVar "TNotAFunction") (EVar "TPatternArity") (EVar "TMissingField") (EVar "TUnknownField") (EVar "TUnknownRecord") (EVar "TFieldNotInAllCtors") (EVar "TRepeatedField") (EVar "TBangOnBool") (EVar "TBindOutsideDo") (EVar "TDoNotMonad") (EVar "TEffectLeak") (EVar "TAliasArity") (EVar "TTypeTooGeneral") (EVar "TMethodMismatch") (EVar "TConflictingImpl") (EVar "TAbstractField") (EVar "TRecursiveAlias") (EVar "TUpdateMultiCtor") (EVar "TVariantUpdateBase") (EVar "TOrPatternBinderTypes") (EVar "TNonrecValueLet") (EVar "TUnknownCtor") (EVar "TNoImpl") (EVar "TMissingConstraint") (EVar "TIncompleteImpl") (EVar "TMissingSuperImpl")))
(DTypeSig false "namesIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesIn" ((PVar "text")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "text") (EVar "stringToChars")) (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EApp (EVar "isWordChar") (EVar "c")) (EVar "c") (ELit (LChar " ")))))) (EVar "stringFromChars")) (EVar "S.words")))
(DTypeSig false "isWordChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWordChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))))
(DTypeSig false "uniqueWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "uniqueWords" ((PVar "words")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "words")) (EVar "omEmpty"))))
(DTypeSig false "isBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBlankLine" ((PVar "row")) (EBinOp "==" (EApp (EVar "trim") (EVar "row")) (ELit (LString ""))))
