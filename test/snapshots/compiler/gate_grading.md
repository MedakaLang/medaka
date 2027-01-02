# META
source_lines=783
stages=DESUGAR,MARK
# SOURCE
-- Whether a native gate reads the exit code and output of every process it starts, judged
-- from the text of the gate's module and of the modules it imports.

import support.path.{hostTextAt, dirOf, joinPath}
import driver.search_roots.{entrySearchRoots, findProjectRootOrSelf}
import driver.import_spelling.{moduleFileOf}
import driver.project_manifest.{readDeps}
import array.{sliceClamped}
import int.{parse as parseInt}
import list.{reverse, zip}
import tools.gate_registry.{
  Gate,
}
import tools.gate_source.{charAtOr, importedModules, stripComments}
import support.char.{isIdentChar, containsWord}
import support.ordmap.{omEmpty, omInsert, omKeys}
import support.util.{
  anyList,
  contains,
  endsWith,
  escStr,
  filterList,
  joinNl,
  splitNl,
  splitOnChar,
  startsWith,
}
import string.{
  contains as strContains,
  fromChars,
  split as strSplit,
  trim,
  words,
}
import char.{isAlphaAscii, isDigit, isLowerAscii}

-- Every current way a `kind = "native"` module can launch a process and get
-- back its exit code and stderr alongside stdout: the sole `<Exec>`
-- primitive (`runVerb`/`runCommandOk`, `stdlib/io.mdk`) and the bounded
-- wrappers built on it (`boundedVerb`/`boundedVerbSeconds`/`boundedInTree`,
-- `runMedaka`, `checkRunBuild` — `stdlib/test_process.mdk` and
-- `test/compiler_cli_test_support.mdk`). This is deliberately about the
-- SPAWN PRIMITIVE, not about `./medaka` specifically — a module that spawns
-- an oracle binary through the same primitives is exactly as in-scope.
rawSpawnMarkers : List String
rawSpawnMarkers = [
  "runVerb",
  "runCommandOk",
  "boundedVerb",
  "boundedVerbSeconds",
  "boundedInTree",
  "runMedaka",
  "checkRunBuild",
]

-- Evidence a spawn's exit code or stderr was read, rather than its stdout
-- alone: a helper whose own contract already grades them (`binaryRanClean`,
-- `verdictOf`, the `expectCheck*`/`expectVerbExitStartsWith*` family,
-- `test_process`'s `expectSpawnFails`/`expectSpawnOk*`), an inline
-- comparison against a code-shaped binding, or the code interpolated into a
-- signature the gate diffs (the shape `diff_compiler_import_order_test.mdk`
-- uses, where `\{intToString checkCode}` is what actually gets compared).
-- A binding of the exit code under any other name is read by `gradesExitName`.
gradeEvidenceMarkers : List String
gradeEvidenceMarkers = [
  "binaryRanClean",
  "verdictOf",
  "expectCheckAccept",
  "expectCheckReject",
  "expectVerbExitStartsWith",
  "expectSpawnFails",
  "expectSpawnOk",
  "processFailure",
  "Code /=",
  "Code ==",
  "code /=",
  "code ==",
  "Code}",
  "code}",
  "expectEqual 0 code",
  "expectEqual 1 code",
]

{- | Structural grading evidence: a chunk whose text contains a match arm
   of the shape `Ok (<int literal>, ...) =>` — a spawn result tuple
   destructured directly on its exit code, with no marker string anywhere
   in sight (`sqlite/test/oracle_support.mdk`'s spawnRaw, #3261 item 2).
   Textual markers alone miss this: the code is read, but never through a
   name or comparison `gradeEvidenceMarkers` recognizes.

   The trailing `=>` is part of the shape, not decoration: without it the
   same text is a plain `Result` construction (`Ok (0, "", "")`), which
   grades nothing. And a tuple that fails the shape only rules itself out,
   so the scan runs to the end of the chunk: a wildcard arm `Ok (_, out, _)
   => Ok out` textually ahead of the grading one must not answer for it. -}
hasOkIntTuple : String -> Bool
hasOkIntTuple text =
  let cs = stringToChars text
  okIntTupleAt cs (arrayLength cs) 0

okIntTupleAt : Array Char -> Int -> Int -> Bool
okIntTupleAt cs n i0 = go i0
  where
    go i
      | i + 4 > n = False
      | okOpenAt cs i && okIntArmAt cs n i = True
      | otherwise = go (i + 1)

okOpenAt : Array Char -> Int -> Bool
okOpenAt cs i =
  arrayGetUnsafe i cs == 'O'
    && arrayGetUnsafe (i + 1) cs == 'k'
    && arrayGetUnsafe (i + 2) cs == ' '
    && arrayGetUnsafe (i + 3) cs == '('

-- `i` sits at the `O` of a matched `Ok (`: the tuple must open with an
-- integer literal followed by a comma, and the paren closing it must be
-- followed by the `=>` that makes the whole thing a match arm.
okIntArmAt : Array Char -> Int -> Int -> Bool
okIntArmAt cs n i =
  intLiteralThenComma cs n (skipLayout cs n (i + 4))
    && arrowAt cs n (skipLayout cs n (closeParen cs n (i + 4) 0))

-- Blanks and newlines alike: a match arm may be written across two lines,
-- and a chunk's text carries its newlines. Separate from the shared
-- `skipBlanks`, whose line-scoped callers must keep stopping at a newline.
skipLayout : Array Char -> Int -> Int -> Int
skipLayout cs n i0 = go i0
  where
    go i
      | i < n && (arrayGetUnsafe i cs == ' ' || arrayGetUnsafe i cs == '\n') =
        go (i + 1)
      | otherwise = i

arrowAt : Array Char -> Int -> Int -> Bool
arrowAt cs n i = charAtOr cs n i == '=' && charAtOr cs n (i + 1) == '>'

-- The index just past the paren that closes the tuple whose own open paren
-- ends at `i`. Nested parens and string literals inside the tuple are
-- stepped over, so `Ok (127, _, Some (e)) =>` and `Ok (0, ")", "")` both
-- close where the eye says they do. `n` when the text runs out first.
closeParen : Array Char -> Int -> Int -> Int -> Int
closeParen cs n i0 depth0 = go i0 depth0
  where
    go i depth
      | i >= n = n
      | arrayGetUnsafe i cs == '"' = go (skipStrLit cs n (i + 1)) depth
      | arrayGetUnsafe i cs == '(' = go (i + 1) (depth + 1)
      | arrayGetUnsafe i cs /= ')' = go (i + 1) depth
      | depth == 0 = i + 1
      | otherwise = go (i + 1) (depth - 1)

-- Index just past the closing `"` of a string literal whose opening quote
-- has already been consumed; a backslashed character never closes it.
skipStrLit : Array Char -> Int -> Int -> Int
skipStrLit cs n i0 = go i0
  where
    go i
      | i >= n = n
      | arrayGetUnsafe i cs == '\\' = go (i + 2)
      | arrayGetUnsafe i cs == '"' = i + 1
      | otherwise = go (i + 1)

-- `i` sits just past `Ok (`, past any blanks: one or more digits followed
-- by a comma is the exit-code-then-rest-of-tuple shape.
intLiteralThenComma : Array Char -> Int -> Int -> Bool
intLiteralThenComma cs n i =
  i < n && isDigit (arrayGetUnsafe i cs) && afterIntLiteral cs n (i + 1)

afterIntLiteral : Array Char -> Int -> Int -> Bool
afterIntLiteral cs n i0 = go i0
  where
    go i
      | i < n && isDigit (arrayGetUnsafe i cs) = go (i + 1)
      | otherwise = i < n && arrayGetUnsafe i cs == ','

{- | Does `text` take a spawn's result apart under some name for the exit code,
   and compare or interpolate that name? The binding is the first component of
   the tuple in `Ok (rc, ...) =>`, `f (Ok (rc, ...)) =` or `(rc, ...) <-`; the
   comparison is `rc ==`, `/= rc`, `expectEqual <int> rc`, `rc}` inside an
   interpolation, or `expectEqual (<int>, …) (rc, …)` with the two in the same
   place. Binding the name alone, or passing it on, grades nothing.

   > gradesExitName "  Ok (rc, out, _) => expectEqual 0 rc"
   True
   > gradesExitName "  (st, _, _) <- run ()\n  if st /= 0 then fail out else pass"
   True
   > gradesExitName "  Ok (rc, out, err) => Ok (rc, out, err)"
   False
   > gradesExitName "  Ok (rc, out, _) => expectEqual (\"x\", 0) (out, rc)"
   True
   > gradesExitName "  Ok (rc, out, _) => expectEqual (rc, \"x\") (rc, out)"
   False -}
gradesExitName : String -> Bool
gradesExitName text =
  let cs = stringToChars text
  let inTuples = namesComparedInTuples cs
  anyList
    (name => contains name inTuples || comparesName cs name)
    (exitNames cs)

-- What `expectEqual (…, <int>, …) (…, x, …)` compares with an integer literal:
-- the text of each such `x`.
namesComparedInTuples : Array Char -> List String
namesComparedInTuples cs = go 0
  where
    n = arrayLength cs
    verb = "expectEqual"
    go i
      | i >= n = []
      | arrayGetUnsafe i cs == '"' = go (skipStrLit cs n (i + 1))
      | arrayGetUnsafe i cs == 'e' && textAt cs i (stringLength verb) == verb =
        let after = i + stringLength verb
        literalPartners cs n (skipLayout cs n after) ++ go after
      | otherwise = go (i + 1)

-- The components of the tuple after the one at [i] that stand where that one
-- holds an integer literal.
literalPartners : Array Char -> Int -> Int -> List String
literalPartners cs n i
  | charAtOr cs n i /= '(' = []
  | otherwise =
    let close = closeParen cs n (i + 1) 0
    let j = skipLayout cs n close
    if charAtOr cs n j /= '(' then
      []
    else
      zip
          (tupleParts cs (i + 1) (close - 1))
          (tupleParts cs (j + 1) (closeParen cs n (j + 1) 0 - 1))
        |> filterList ((expected, _) => isSome (parseInt expected))
        |> map snd

-- The text between [from] and [stop] cut at the commas no bracket or string
-- holds, each part trimmed.
tupleParts : Array Char -> Int -> Int -> List String
tupleParts cs from stop = go from from 0
  where
    part start i = trim (textAt cs start (i - start))
    go start i depth
      | i >= stop = [part start stop]
      | otherwise = match arrayGetUnsafe i cs
        '"' => go start (skipStrLit cs stop (i + 1)) depth
        '(' | '[' | '{' => go start (i + 1) (depth + 1)
        ')' | ']' | '}' => go start (i + 1) (depth - 1)
        ',' if depth == 0 => part start i :: go (i + 1) (i + 1) 0
        _ => go start (i + 1) depth

-- Each lowercase name a tuple pattern of [cs] gives its first component, once.
exitNames : Array Char -> List String
exitNames cs = omKeys (go 0 omEmpty)
  where
    n = arrayLength cs
    go i seen
      | i >= n = seen
      | arrayGetUnsafe i cs == '"' = go (skipStrLit cs n (i + 1)) seen
      | arrayGetUnsafe i cs == '(' = match exitNameAt cs n i
        Some name => go (i + 1) (omInsert name () seen)
        None => go (i + 1) seen
      | otherwise = go (i + 1) seen

-- The name after the `(` at [i], when the tuple there is a pattern.
exitNameAt : Array Char -> Int -> Int -> Option String
exitNameAt cs n i =
  let start = skipLayout cs n (i + 1)
  let name = fromChars (identPrefixGo cs n start)
  let close = closeParen cs n (i + 1) 0
  if name /= ""
    && isLowerAscii (arrayGetUnsafe start cs)
    && charAtOr cs n (start + stringLength name) == ','
    && bindsTuple cs n (i >= 3 && okOpenAt cs (i - 3)) close then
    Some name
  else
    None

-- What follows a tuple's own `)` when the tuple is a pattern: `<-` always, and
-- `=>` or a clause's `=` after `Ok (...)`, whose brackets may close first.
bindsTuple : Array Char -> Int -> Bool -> Int -> Bool
bindsTuple cs n afterOk close =
  let i = skipClosers cs n close
  let c = charAtOr cs n i
  let next = charAtOr cs n (i + 1)
  c == '<' && next == '-' || afterOk && c == '=' && next /= '='

skipClosers : Array Char -> Int -> Int -> Int
skipClosers cs n i0 = go i0
  where
    go i =
      let c = charAtOr cs n i
      if i < n && (c == ' ' || c == '\n' || c == ')') then go (i + 1) else i

-- Is [name] an operand of `==` or `/=`, the actual of an `expectEqual` whose
-- expected value is an integer literal, or the end of an interpolation?
comparesName : Array Char -> String -> Bool
comparesName cs name = go 0
  where
    n = arrayLength cs
    width = stringLength name
    go i
      | i + width > n = False
      | wordAt i && (comparedAfter (i + width) || comparedBefore i) = True
      | otherwise = go (i + 1)
    first = charAtOr (stringToChars name) width 0
    wordAt i =
      arrayGetUnsafe i cs == first
        && textAt cs i width == name
        && (i == 0 || not (isIdentChar (arrayGetUnsafe (i - 1) cs)))
        && not (isIdentChar (charAtOr cs n (i + width)))
    comparedAfter i =
      charAtOr cs n i == '}'
        || contains (textAt cs (skipLayout cs n i) 2) ["==", "/="]
    comparedBefore i = match reverse (words (textAt cs (i - 40) 40))
      op :: _ if op == "==" || op == "/=" => True
      expected :: verb :: _ =>
        isSome (parseInt expected) && endsWith "expectEqual" verb
      _ => False

-- The characters of [cs] from [i], at most [width], clipped at both ends.
textAt : Array Char -> Int -> Int -> String
textAt cs i width = stringFromChars (sliceClamped i (i + width) cs)

-- Grading evidence, in any register: a textual marker, the structural
-- `Ok (<int>, ...)` shape, or a comparison of the name the exit code was bound
-- to. The three call sites below all reduce to this one predicate so the
-- registers can never drift apart between them.
hasGradingEvidence : String -> Bool
hasGradingEvidence text =
  any (m => strContains m text) gradeEvidenceMarkers
    || hasOkIntTuple text
    || gradesExitName text

{- | One top-level binding of a gate module: the comment-stripped lines from
   a column-0 identifier down to the next one, with a binding's signature and
   its several clauses folded back into one chunk.

   `callName` is the name other bindings call this one by. A `test "…"` block
   is named by its label instead and is called by nothing, so it carries
   `None` — two adjacent blocks would otherwise share the name `test`, fold
   into one chunk, and let either one's grading answer for the other's
   spawn.

   `file` is the module the chunk was read from, tree-root-relative. The
   analysis spans a gate module and the helper modules it imports, so a chunk
   no longer implies the gate's own `run` path, and `file` is what a violation
   message must name for the reader to open the right file. It is also half of
   a chunk's identity: two modules routinely hold a binding at the same line
   number. -}
data GateChunk = GateChunk {
  file : String,
  name : String,
  callName : Option String,
  line : Int,
  text : String,
}

startsChunk : String -> Bool
startsChunk l =
  let cs = stringToChars l
  if arrayLength cs == 0 then
    False
  else
    let c = arrayGetUnsafe 0 cs
    isAlphaAscii c || c == '_'

identPrefix : String -> String
identPrefix s =
  let cs = stringToChars s
  fromChars (identPrefixGo cs (arrayLength cs) 0)

identPrefixGo : Array Char -> Int -> Int -> List Char
identPrefixGo cs n i0 = go i0
  where
    go i
      | i >= n = []
      | isIdentChar (arrayGetUnsafe i cs) = arrayGetUnsafe i cs :: go (i + 1)
      | otherwise = []

testLabel : String -> Option String
testLabel l = match splitOnChar '"' l
  _ :: lbl :: _ :: _ => Some lbl
  _ => None

chunkNames : String -> (String, Option String)
chunkNames l =
  let h = identPrefix l
  if h /= "test" then
    (h, Some h)
  else match testLabel l
    Some lbl => ("test \{escStr lbl}", None)
    None => (h, Some h)

{- | The chunks of one module: its comment-stripped lines, split into top-level
   bindings, each stamped with `file` so a violation can name its own module. -}
gateChunks : String -> List String -> List GateChunk
gateChunks file ls = foldClauses (rawChunks file ls 1)

rawChunks : String -> List String -> Int -> List GateChunk
rawChunks _ [] _ = []
rawChunks file (l :: ls) n
  | not (startsChunk l) = rawChunks file ls (n + 1)
  | otherwise = match chunkBody ls (n + 1)
    (body, rest, n2) => match chunkNames l
      (nm, cn) =>
        GateChunk {
            file = file,
            name = nm,
            callName = cn,
            line = n,
            text = joinNl (l :: body),
          }
          :: rawChunks file rest n2

chunkBody : List String -> Int -> (List String, List String, Int)
chunkBody [] n = ([], [], n)
chunkBody (l :: ls) n
  | startsChunk l = ([], l :: ls, n)
  | otherwise = match chunkBody ls (n + 1)
    (body, rest, n2) => (l :: body, rest, n2)

-- A signature and its clauses, or the several clauses of one binding, are
-- consecutive chunks under one call name: fold them so that a binding is one
-- chunk. A `test` block has no call name, so two of them never fold.
foldClauses : List GateChunk -> List GateChunk
foldClauses [] = []
foldClauses (c :: cs) = match foldClauses cs
  [] => [c]
  d :: rest =>
    if isSome c.callName && c.callName == d.callName then
      GateChunk { c | text = "\{c.text}\n\{d.text}" } :: rest
    else
      c :: d :: rest

{- | Does `text` hold a spawn whose result is not discarded?

   A spawn bound to the wildcard — `let _ = runVerb "rm" ["-rf", scratch]` —
   is the scratch-cleanup shape: it asserts nothing, so it has nothing to
   grade and cannot be the vacuous row this clause exists to catch. -}
liveSpawn : String -> Bool
liveSpawn text = anyList liveSpawnLine (splitNl text)

liveSpawnLine : String -> Bool
liveSpawnLine l = anyList (m => liveSpawnAt m l) rawSpawnMarkers

liveSpawnAt : String -> String -> Bool
liveSpawnAt m l = match strSplit m l
  before :: _ :: _ => not (bindsWildcard before)
  _ => False

{- | True when `prefix` ends in a `let _ = ` binding: the `let` keyword, then
   a standalone `_`, then `=` (not the `_ =>` of a catch-all match arm).
   Scoped to `let`-bound wildcards specifically, not any wildcard anywhere in
   `prefix` — a clause head's own wildcard PARAMETER (`sweepOne _ = match
   spawn ...`) also puts a `_` ahead of an `=` on the line, but that `=` binds
   the clause's return value, not the spawn's result, to the wildcard.

   > bindsWildcard "let _ = "
   True

   > bindsWildcard "sweepOne _ = match "
   False

   > bindsWildcard "outlet _ = "
   False

   > bindsWildcard "n = "
   False -}
bindsWildcard : String -> Bool
bindsWildcard prefix =
  let cs = stringToChars prefix
  bindsWildcardGo cs (arrayLength cs) 0

bindsWildcardGo : Array Char -> Int -> Int -> Bool
bindsWildcardGo cs n i0 = go i0
  where
    go i
      | i >= n = False
      | arrayGetUnsafe i cs /= '_' = go (i + 1)
      | i > 0 && isIdentChar (arrayGetUnsafe (i - 1) cs) = go (i + 1)
      | otherwise =
        let j = skipBlanks cs n (i + 1)
        if charAtOr cs n j == '='
          && charAtOr cs n (j + 1) /= '>'
          && precededByLet cs i then
          True
        else
          go (i + 1)

skipBlanks : Array Char -> Int -> Int -> Int
skipBlanks cs n i0 = go i0
  where
    go i
      | i < n && arrayGetUnsafe i cs == ' ' = go (i + 1)
      | otherwise = i

skipBlanksBack : Array Char -> Int -> Int
skipBlanksBack cs i
  | i > 0 && arrayGetUnsafe (i - 1) cs == ' ' = skipBlanksBack cs (i - 1)
  | otherwise = i

-- True when the `let` keyword, as a whole word, immediately precedes
-- position `i` (blanks allowed between).
precededByLet : Array Char -> Int -> Bool
precededByLet cs i =
  let k = skipBlanksBack cs i
  k >= 3
    && arrayGetUnsafe (k - 3) cs == 'l'
    && arrayGetUnsafe (k - 2) cs == 'e'
    && arrayGetUnsafe (k - 1) cs == 't'
    && (k == 3 || not (isIdentChar (arrayGetUnsafe (k - 4) cs)))

{- | The spawn sites in `src` that no grading evidence answers for.

   Per SITE, not per file (#2899 route 3): once several gates share one
   runner module, a single graded row would otherwise clear every other row
   in that module — including a row added later that spawns a process and
   never grades it.

   A spawning chunk is answered for when the evidence sits in the chunk
   itself, in a chunk it calls, or in a chunk that calls it: the three ways a
   spawn's exit code legitimately leaves the binding that obtained it (graded
   here, handed to a grading helper, or returned to a grading caller). One
   level each way — the point is to see every row, not to chase a call
   graph.

   `cs` spans the gate module (`gateFile`, its comment-stripped text
   `gateText`) and the helper modules it imports, so a spawn routed through a
   helper is seen, and a helper's spawn is answered by the caller that grades
   it across the file boundary. -}
ungradedSpawnSites : String -> String -> List GateChunk -> List GateChunk
ungradedSpawnSites gateFile gateText cs =
  let sites =
    filterList (c => spawningChunk c && gateReaches gateFile gateText cs c) cs
  filterList (c => not (spawnAnswered gateFile cs c)) sites

spawningChunk : GateChunk -> Bool
spawningChunk c = c.name /= "import" && liveSpawn c.text

{- | Is this spawning chunk one THIS gate answers for?

   Everything in the gate's own module is. A followed helper's binding is
   when the gate names it — imports it, or calls it — or when the gate names
   another helper binding that itself names it. One helper serves many gates:
   `test/compiler_cli_test_support.mdk` serves eighteen, and without the
   naming requirement a spawn helper that eighteen of them never touch would
   be eighteen violations, each demanding grading from a gate that cannot
   reach the binding to grade it.

   The one relay hop mirrors `relaysFor` on the answering side: a helper
   module routinely exports a thin wrapper and keeps the spawn one call
   deeper, so a gate importing spawnOut never writes the name spawnRaw
   and would otherwise never LOOK at the binding that spawns. The relaying
   chunk must itself be named by the gate, so reach still stops at what the
   gate wrote; a helper binding no gate names stays out of that gate's
   report. An `import` chunk is not a relay — its text lists names rather
   than calling them, so any two names in one import block would vouch for
   each other. -}
gateReaches : String -> String -> List GateChunk -> GateChunk -> Bool
gateReaches gateFile gateText cs c =
  c.file == gateFile
    || namedInGateText gateText c
    || anyList (d => relayReaches gateText c d) cs

namedInGateText : String -> GateChunk -> Bool
namedInGateText gateText c = match c.callName
  None => False
  Some nm => containsWord nm gateText

-- `d` is a binding the gate itself names which in turn names `c`: the gate
-- reaches `c` through it.
relayReaches : String -> GateChunk -> GateChunk -> Bool
relayReaches gateText c d
  | d.name == "import" = False
  | d.file == c.file && d.line == c.line = False
  | otherwise = namedInGateText gateText d && namesOther d c

spawnAnswered : String -> List GateChunk -> GateChunk -> Bool
spawnAnswered gateFile cs c =
  hasGradingEvidence c.text
    || anyList (d => gradesFor c d) cs
    || c.file /= gateFile && anyList (d => relaysFor cs c d) cs

{- | `d` hands `c`'s spawn on to something that grades it: `d` names `c`, and
   `d` is itself answered.

   The one extra hop a followed helper earns, and only a followed helper. An
   import inserts a binding between the spawn primitive and the gate's own
   code — `boundedInTree` (helper) ← strictly (gate) ← expectWall (gate,
   grades) — so a helper's spawn sits one level further from its grading than
   an in-module spawn ever does. Within the gate's own module the rule stays
   exactly one level each way, so a gate that could report a site before still
   reports it. -}
relaysFor : List GateChunk -> GateChunk -> GateChunk -> Bool
relaysFor cs c d
  | d.name == "import" = False
  | d.file == c.file && d.line == c.line = False
  | not (namesOther d c) = False
  | hasGradingEvidence d.text = True
  | otherwise = anyList (e => gradesFor d e) cs

{- | `d` is grading evidence that answers for `c`'s spawn: `d` carries a
   marker and the two name each other.

   An `import` chunk can never be that `d`. Adjacent import lines fold into
   one chunk whose text unions every name on the run, so an import block that
   happens to bring in a marker name — `processFailure`, `expectSpawnFails` —
   would otherwise "grade" every other name the same block imports, including
   a spawn helper imported two lines down that nothing grades. The names sit
   in one block because a module needs both, which is not a code
   relationship. `spawningChunk` already rules an import chunk out on the `c`
   side; this is the same exclusion on the answering side. -}
gradesFor : GateChunk -> GateChunk -> Bool
gradesFor c d
  | d.name == "import" = False
  | d.file == c.file && d.line == c.line = False
  | not (hasGradingEvidence d.text) = False
  | otherwise = namesOther c d || namesOther d c

namesOther : GateChunk -> GateChunk -> Bool
namesOther a b = match b.callName
  None => False
  Some nm => containsWord nm a.text

siteError : String -> GateChunk -> String
siteError name c =
  "\{name}: \{c.file}:\{intToString c.line}: `\{c.name}` spawns a process (via runVerb/boundedVerb/boundedInTree/runMedaka/checkRunBuild) but neither it, anything it calls, nor anything calling it reads the exit code or stderr that spawn returned — grade them too, e.g. via compiler_cli_test_support's expectCheck*/expectVerbExitStartsWith*/binaryRanClean or test_process's expectSpawnFails/expectSpawnOkLine, or by comparing the code where it is bound: with `Ok (code, out, _)`, write `expectEqual 0 code`, `expectEqual (0, want) (code, out)`, `code == 0` or `\\{code}` in a compared text, or match `Ok (0, out, _) =>`. A caller or callee one step away counts; one further off does not"

-- ── following a gate module's helper imports ────────────────────────────────

{- | Where one `import` in a gate module leads.

   `Followed` is a project-local module whose source the analysis reads: its
   spawns are the gate's spawns, and its grading is the gate's grading.
   `Elsewhere` is the stdlib or a declared dependency — code the gate consumes
   rather than owns, whose exported names the marker lists already speak for,
   so reading it would turn every `runVerb` in `stdlib/io.mdk` into a gate's
   ungraded site. `Unresolvable` is an import that names no module file at
   all: the analysis cannot see what it does, and saying so is the difference
   between "nothing to grade" and "nothing was looked at". -}
data ImportTarget = Followed String String | Elsewhere | Unresolvable

{- | The chunks the grading clause judges for one gate module: its own, plus
   those of every project-local module it imports, together with a message for
   each import that could not be followed.

   `resolve` is the seam. The production caller hands it a resolver over the
   tree; a test hands it a table of fixture sources, which is why the
   following rules are checkable without a file on disk.

   One level: a followed helper's own imports are read only to recognise a
   cycle back to the gate, never to pull in a third module. The clause exists
   to see the spawn a gate reaches by importing one helper, not to close over
   a program. -}
gradeChunks : (String -> <IO> ImportTarget) ->
  String ->
  List String ->
  <IO> (List String, List GateChunk)
gradeChunks resolve file ls =
  match followImports resolve file (importedModules ls)
    (errs, helperChunks) => (errs, gateChunks file ls ++ helperChunks)

followImports : (String -> <IO> ImportTarget) ->
  String ->
  List String ->
  <IO> (List String, List GateChunk)
followImports resolve file xs0 = go xs0
  where
    go [] = ([], [])
    go (m :: ms) = match followOne resolve file m
      (errs, cs) => match go ms
        (errs2, cs2) => (errs ++ errs2, cs ++ cs2)

followOne : (String -> <IO> ImportTarget) ->
  String ->
  String ->
  <IO> (List String, List GateChunk)
followOne resolve file m = match resolve m
  Elsewhere => ([], [])
  Unresolvable => (
    [
      "imports '\{m}', which names no module file under the gate's own search roots, the stdlib, or a declared dependency — process grading cannot be checked through an import it cannot resolve",
    ],
    [],
  )
  Followed path src =>
    let ls = stripComments src
    if path == file then
      (
        [
          "imports '\{m}', which resolves back to the gate module itself — an import cycle, which the loader rejects before any grading question arises",
        ],
        [],
      )
    else if importsBack resolve file (importedModules ls) then
      (
        [
          "imports '\{m}', which imports it back — an import cycle, which the loader rejects before any grading question arises",
        ],
        [],
      )
    else
      ([], gateChunks path ls)

importsBack : (String -> <IO> ImportTarget) ->
  String ->
  List String ->
  <IO> Bool
importsBack resolve file mods0 = go mods0
  where
    go [] = False
    go (m :: ms) = match resolve m
      Followed path _ => path == file || go ms
      _ => go ms

{- | Resolve one import with the loader's own resolution (`moduleFileOf`) for
   a module sitting in `roots` (its own directory, then its project root):
   project-local first, then a `[dependencies]` module or the stdlib, neither
   of which is followed. -}
resolveGateImport : String ->
  List String ->
  List (String, String) ->
  String ->
  <IO> ImportTarget
resolveGateImport root roots deps m = match moduleFileOf [] roots m
  Some p => match readFile p
    Ok src => Followed (relToRoot root p) src
    Err _ => Unresolvable
  None =>
    if isSome (moduleFileOf deps [joinPath root "stdlib"] m) then
      Elsewhere
    else
      Unresolvable

export
relToRoot : String -> String -> String
relToRoot root p =
  let pre = "\{root}/"
  if startsWith pre p then
    stringSlice (stringLength pre) (stringLength p) p
  else
    p

nativeGradeErrors : String -> Gate -> <IO> List String
nativeGradeErrors root g
  | g.kind /= "native" = []
  | otherwise =
    let path = joinPath root g.run
    match readFile path
      Err m => [
        "\{g.name}: kind 'native' but its module cannot be read to check process grading: \{g.run}: \{hostTextAt path m}",
      ]
      Ok src =>
        let dir = dirOf path
        let roots = entrySearchRoots dir
        let deps = readDeps (findProjectRootOrSelf dir)
        gradeViolations
          (m => resolveGateImport root roots deps m)
          g.name
          g.run
          src

{- | Everything the native-grading clause has to say about one gate module,
   given a way to resolve its imports.

   The resolver is the seam the sibling test drives: a table of fixture
   sources in place of the tree, so which imports get followed, what a cycle
   or an unresolvable import says, and whose file:line a violation names are
   all checkable without a gate on disk. -}
gradeViolations : (String -> <IO> ImportTarget) ->
  String ->
  String ->
  String ->
  <IO> List String
gradeViolations resolve name file src =
  let ls = stripComments src
  let gateText = joinNl ls
  match gradeChunks resolve file ls
    (errs, cs) =>
      map (e => "\{name}: \{file}: \{e}") errs
        ++ map (siteError name) (ungradedSpawnSites file gateText cs)

export
nativeGradeViolations : String -> List Gate -> <IO> List String
nativeGradeViolations root gates = flatMap (nativeGradeErrors root) gates
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "entrySearchRoots" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false))))
(DUse false (UseGroup ("tools" "gate_source") ((mem "charAtOr" false) (mem "importedModules" false) (mem "stripComments" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "containsWord" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "endsWith" false) (mem "escStr" false) (mem "filterList" false) (mem "joinNl" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "fromChars" false) (mem "split" false "strSplit") (mem "trim" false) (mem "words" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isDigit" false) (mem "isLowerAscii" false))))
(DTypeSig false "rawSpawnMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "rawSpawnMarkers" () (EListLit (ELit (LString "runVerb")) (ELit (LString "runCommandOk")) (ELit (LString "boundedVerb")) (ELit (LString "boundedVerbSeconds")) (ELit (LString "boundedInTree")) (ELit (LString "runMedaka")) (ELit (LString "checkRunBuild"))))
(DTypeSig false "gradeEvidenceMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gradeEvidenceMarkers" () (EListLit (ELit (LString "binaryRanClean")) (ELit (LString "verdictOf")) (ELit (LString "expectCheckAccept")) (ELit (LString "expectCheckReject")) (ELit (LString "expectVerbExitStartsWith")) (ELit (LString "expectSpawnFails")) (ELit (LString "expectSpawnOk")) (ELit (LString "processFailure")) (ELit (LString "Code /=")) (ELit (LString "Code ==")) (ELit (LString "code /=")) (ELit (LString "code ==")) (ELit (LString "Code}")) (ELit (LString "code}")) (ELit (LString "expectEqual 0 code")) (ELit (LString "expectEqual 1 code"))))
(DTypeSig false "hasOkIntTuple" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasOkIntTuple" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "okIntTupleAt") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "okIntTupleAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntTupleAt" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EVar "i")) (EApp (EApp (EApp (EVar "okIntArmAt") (EVar "cs")) (EVar "n")) (EVar "i"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "okOpenAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "okOpenAt" ((PVar "cs") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "O"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "k")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar " ")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "(")))))
(DTypeSig false "okIntArmAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntArmAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "intLiteralThenComma") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4))))) (EApp (EApp (EApp (EVar "arrowAt") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (ELit (LInt 0)))))))
(DTypeSig false "skipLayout" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipLayout" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " "))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "arrowAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "arrowAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "="))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar ">")))))
(DTypeSig false "closeParen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "closeParen" ((PVar "cs") (PVar "n") (PVar "i0") (PVar "depth0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "depth")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ")"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "depth0"))))
(DTypeSig false "skipStrLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipStrLit" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "intLiteralThenComma" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "intLiteralThenComma" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EApp (EVar "afterIntLiteral") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "afterIntLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "afterIntLiteral" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ",")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "gradesExitName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "gradesExitName" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoLet false false (PVar "inTuples") (EApp (EVar "namesComparedInTuples") (EVar "cs"))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "inTuples")) (EApp (EApp (EVar "comparesName") (EVar "cs")) (EVar "name"))))) (EApp (EVar "exitNames") (EVar "cs"))))))
(DTypeSig false "namesComparedInTuples" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesComparedInTuples" ((PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "verb" (clause () (ELit (LString "expectEqual")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "e"))) (EBinOp "==" (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "i")) (EApp (EVar "stringLength") (EVar "verb"))) (EVar "verb"))) (EBlock (DoLet false false (PVar "after") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "verb")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "literalPartners") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "after"))) (EApp (EVar "go") (EVar "after"))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "literalPartners" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "literalPartners" ((PVar "cs") (PVar "n") (PVar "i")) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "("))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "close") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "close"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "j")) (ELit (LChar "("))) (EListLit) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EApp (EApp (EApp (EVar "tupleParts") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "close") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "tupleParts") (EVar "cs")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "-" (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 1))))) (EApp (EVar "filterList") (ELam ((PTuple (PVar "expected") PWild)) (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "expected")))))) (EApp (EVar "map") (EVar "snd")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tupleParts" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tupleParts" ((PVar "cs") (PVar "from") (PVar "stop")) (ELetGroup ((lgb "part" (clause ((PVar "start") (PVar "i")) (EApp (EVar "trim") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "start")) (EBinOp "-" (EVar "i") (EVar "start")))))) (lgb "go" (clause ((PVar "start") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "stop")) (EListLit (EApp (EApp (EVar "part") (EVar "start")) (EVar "stop"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (arm (PLit (LChar "\"")) () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "stop")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "depth"))) (arm (POr (PLit (LChar "(")) (PLit (LChar "[")) (PLit (LChar "{"))) () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (POr (PLit (LChar ")")) (PLit (LChar "]")) (PLit (LChar "}"))) () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar ",")) ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EBinOp "::" (EApp (EApp (EVar "part") (EVar "start")) (EVar "i")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "from")) (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "exitNames" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exitNames" ((PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i") (PVar "seen")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "seen") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "seen")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EMatch (EApp (EApp (EApp (EVar "exitNameAt") (EVar "cs")) (EVar "n")) (EVar "i")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "omEmpty")))))
(DTypeSig false "exitNameAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exitNameAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "name") (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EVar "n")) (EVar "start")))) (DoLet false false (PVar "close") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "isLowerAscii") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "name")))) (ELit (LChar ",")))) (EApp (EApp (EApp (EApp (EVar "bindsTuple") (EVar "cs")) (EVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 3))) (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 3)))))) (EVar "close"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))
(DTypeSig false "bindsTuple" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "bindsTuple" ((PVar "cs") (PVar "n") (PVar "afterOk") (PVar "close")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "skipClosers") (EVar "cs")) (EVar "n")) (EVar "close"))) (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "<"))) (EBinOp "==" (EVar "next") (ELit (LChar "-")))) (EBinOp "&&" (EBinOp "&&" (EVar "afterOk") (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "/=" (EVar "next") (ELit (LChar "="))))))))
(DTypeSig false "skipClosers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipClosers" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))) (EBinOp "==" (EVar "c") (ELit (LChar ")"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "comparesName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "comparesName" ((PVar "cs") (PVar "name")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "width" (clause () (EApp (EVar "stringLength") (EVar "name")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EVar "width")) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "wordAt") (EVar "i")) (EBinOp "||" (EApp (EVar "comparedAfter") (EBinOp "+" (EVar "i") (EVar "width"))) (EApp (EVar "comparedBefore") (EVar "i")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "first" (clause () (EApp (EApp (EApp (EVar "charAtOr") (EApp (EVar "stringToChars") (EVar "name"))) (EVar "width")) (ELit (LInt 0))))) (lgb "wordAt" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "first")) (EBinOp "==" (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "i")) (EVar "width")) (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (EVar "width")))))))) (lgb "comparedAfter" (clause ((PVar "i")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "}"))) (EApp (EApp (EVar "contains") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "i"))) (ELit (LInt 2)))) (EListLit (ELit (LString "==")) (ELit (LString "/="))))))) (lgb "comparedBefore" (clause ((PVar "i")) (EMatch (EApp (EVar "reverse") (EApp (EVar "words") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 40)))) (ELit (LInt 40))))) (arm (PCons (PVar "op") PWild) ((GBool (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))))) (EVar "True")) (arm (PCons (PVar "expected") (PCons (PVar "verb") PWild)) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "expected"))) (EApp (EApp (EVar "endsWith") (ELit (LString "expectEqual"))) (EVar "verb")))) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "textAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "textAt" ((PVar "cs") (PVar "i") (PVar "width")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "i")) (EBinOp "+" (EVar "i") (EVar "width"))) (EVar "cs"))))
(DTypeSig false "hasGradingEvidence" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasGradingEvidence" ((PVar "text")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EApp (EVar "strContains") (EVar "m")) (EVar "text")))) (EVar "gradeEvidenceMarkers")) (EApp (EVar "hasOkIntTuple") (EVar "text"))) (EApp (EVar "gradesExitName") (EVar "text"))))
(DData Private "GateChunk" () ((variant "GateChunk" (ConNamed (field "file" (TyCon "String")) (field "name" (TyCon "String")) (field "callName" (TyApp (TyCon "Option") (TyCon "String"))) (field "line" (TyCon "Int")) (field "text" (TyCon "String"))))) ())
(DTypeSig false "startsChunk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsChunk" ((PVar "l")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "l"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (DoExpr (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))))))
(DTypeSig false "identPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "identPrefix" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)))))))
(DTypeSig false "identPrefixGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "identPrefixGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "testLabel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "testLabel" ((PVar "l")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "l")) (arm (PCons PWild (PCons (PVar "lbl") (PCons PWild PWild))) () (EApp (EVar "Some") (EVar "lbl"))) (arm PWild () (EVar "None"))))
(DTypeSig false "chunkNames" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "chunkNames" ((PVar "l")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "identPrefix") (EVar "l"))) (DoExpr (EIf (EBinOp "/=" (EVar "h") (ELit (LString "test"))) (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h"))) (EMatch (EApp (EVar "testLabel") (EVar "l")) (arm (PCon "Some" (PVar "lbl")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "test ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "lbl")))) (ELit (LString ""))) (EVar "None"))) (arm (PCon "None") () (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h")))))))))
(DTypeSig false "gateChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk")))))
(DFunDef false "gateChunks" ((PVar "file") (PVar "ls")) (EApp (EVar "foldClauses") (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (ELit (LInt 1)))))
(DTypeSig false "rawChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "rawChunks" (PWild (PList) PWild) (EListLit))
(DFunDef false "rawChunks" ((PVar "file") (PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "not") (EApp (EVar "startsChunk") (EVar "l"))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (EMatch (EApp (EVar "chunkNames") (EVar "l")) (arm (PTuple (PVar "nm") (PVar "cn")) () (EBinOp "::" (ERecordCreate "GateChunk" ((fa "file" (EVar "file")) (fa "name" (EVar "nm")) (fa "callName" (EVar "cn")) (fa "line" (EVar "n")) (fa "text" (EApp (EVar "joinNl") (EBinOp "::" (EVar "l") (EVar "body")))))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "rest")) (EVar "n2"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chunkBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "chunkBody" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "chunkBody" ((PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "startsChunk") (EVar "l")) (ETuple (EListLit) (EBinOp "::" (EVar "l") (EVar "ls")) (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (ETuple (EBinOp "::" (EVar "l") (EVar "body")) (EVar "rest") (EVar "n2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "foldClauses" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))
(DFunDef false "foldClauses" ((PList)) (EListLit))
(DFunDef false "foldClauses" ((PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EVar "foldClauses") (EVar "cs")) (arm (PList) () (EListLit (EVar "c"))) (arm (PCons (PVar "d") (PVar "rest")) () (EIf (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "c") "callName")) (EBinOp "==" (EFieldAccess (EVar "c") "callName") (EFieldAccess (EVar "d") "callName"))) (EBinOp "::" (EVariantUpdate "GateChunk" (EVar "c") ((fa "text" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "text"))) (ELit (LString "")))))) (EVar "rest")) (EBinOp "::" (EVar "c") (EBinOp "::" (EVar "d") (EVar "rest")))))))
(DTypeSig false "liveSpawn" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawn" ((PVar "text")) (EApp (EApp (EVar "anyList") (EVar "liveSpawnLine")) (EApp (EVar "splitNl") (EVar "text"))))
(DTypeSig false "liveSpawnLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawnLine" ((PVar "l")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "liveSpawnAt") (EVar "m")) (EVar "l")))) (EVar "rawSpawnMarkers")))
(DTypeSig false "liveSpawnAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "liveSpawnAt" ((PVar "m") (PVar "l")) (EMatch (EApp (EApp (EVar "strSplit") (EVar "m")) (EVar "l")) (arm (PCons (PVar "before") (PCons PWild PWild)) () (EApp (EVar "not") (EApp (EVar "bindsWildcard") (EVar "before")))) (arm PWild () (EVar "False"))))
(DTypeSig false "bindsWildcard" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "bindsWildcard" ((PVar "prefix")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "prefix"))) (DoExpr (EApp (EApp (EApp (EVar "bindsWildcardGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "bindsWildcardGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "bindsWildcardGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "False") (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "_"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipBlanks") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "j")) (ELit (LChar "="))) (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (ELit (LChar ">")))) (EApp (EApp (EVar "precededByLet") (EVar "cs")) (EVar "i"))) (EVar "True") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanks" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipBlanks" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " ")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanksBack" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipBlanksBack" ((PVar "cs") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar " ")))) (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "precededByLet" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "precededByLet" ((PVar "cs") (PVar "i")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EVar "i"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "l")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "e")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "t")))) (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 3))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 4)))) (EVar "cs")))))))))
(DTypeSig false "ungradedSpawnSites" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "ungradedSpawnSites" ((PVar "gateFile") (PVar "gateText") (PVar "cs")) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "spawningChunk") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "gateReaches") (EVar "gateFile")) (EVar "gateText")) (EVar "cs")) (EVar "c"))))) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "spawnAnswered") (EVar "gateFile")) (EVar "cs")) (EVar "c"))))) (EVar "sites")))))
(DTypeSig false "spawningChunk" (TyFun (TyCon "GateChunk") (TyCon "Bool")))
(DFunDef false "spawningChunk" ((PVar "c")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "name") (ELit (LString "import"))) (EApp (EVar "liveSpawn") (EFieldAccess (EVar "c") "text"))))
(DTypeSig false "gateReaches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool"))))))
(DFunDef false "gateReaches" ((PVar "gateFile") (PVar "gateText") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "c"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relayReaches") (EVar "gateText")) (EVar "c")) (EVar "d")))) (EVar "cs"))))
(DTypeSig false "namedInGateText" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namedInGateText" ((PVar "gateText") (PVar "c")) (EMatch (EFieldAccess (EVar "c") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EVar "gateText")))))
(DTypeSig false "relayReaches" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relayReaches" ((PVar "gateText") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "spawnAnswered" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "spawnAnswered" ((PVar "gateFile") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "c") "text")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "gradesFor") (EVar "c")) (EVar "d")))) (EVar "cs"))) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relaysFor") (EVar "cs")) (EVar "c")) (EVar "d")))) (EVar "cs")))))
(DTypeSig false "relaysFor" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relaysFor" ((PVar "cs") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EVar "False") (EIf (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "gradesFor") (EVar "d")) (EVar "e")))) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "gradesFor" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "gradesFor" ((PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EApp (EVar "namesOther") (EVar "c")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "namesOther" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namesOther" ((PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EFieldAccess (EVar "a") "text")))))
(DTypeSig false "siteError" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "String"))))
(DFunDef false "siteError" ((PVar "name") (PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "c") "line")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "` spawns a process (via runVerb/boundedVerb/boundedInTree/runMedaka/checkRunBuild) but neither it, anything it calls, nor anything calling it reads the exit code or stderr that spawn returned — grade them too, e.g. via compiler_cli_test_support's expectCheck*/expectVerbExitStartsWith*/binaryRanClean or test_process's expectSpawnFails/expectSpawnOkLine, or by comparing the code where it is bound: with `Ok (code, out, _)`, write `expectEqual 0 code`, `expectEqual (0, want) (code, out)`, `code == 0` or `\\{code}` in a compared text, or match `Ok (0, out, _) =>`. A caller or callee one step away counts; one further off does not"))))
(DData Private "ImportTarget" () ((variant "Followed" (ConPos (TyCon "String") (TyCon "String"))) (variant "Elsewhere" (ConPos)) (variant "Unresolvable" (ConPos))) ())
(DTypeSig false "gradeChunks" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "gradeChunks" ((PVar "resolve") (PVar "file") (PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "followImports") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (arm (PTuple (PVar "errs") (PVar "helperChunks")) () (ETuple (EVar "errs") (EBinOp "++" (EApp (EApp (EVar "gateChunks") (EVar "file")) (EVar "ls")) (EVar "helperChunks"))))))
(DTypeSig false "followImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followImports" ((PVar "resolve") (PVar "file") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EApp (EApp (EVar "followOne") (EVar "resolve")) (EVar "file")) (EVar "m")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EMatch (EApp (EVar "go") (EVar "ms")) (arm (PTuple (PVar "errs2") (PVar "cs2")) () (ETuple (EBinOp "++" (EVar "errs") (EVar "errs2")) (EBinOp "++" (EVar "cs") (EVar "cs2")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "followOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followOne" ((PVar "resolve") (PVar "file") (PVar "m")) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Elsewhere") () (ETuple (EListLit) (EListLit))) (arm (PCon "Unresolvable") () (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which names no module file under the gate's own search roots, the stdlib, or a declared dependency — process grading cannot be checked through an import it cannot resolve")))) (EListLit))) (arm (PCon "Followed" (PVar "path") (PVar "src")) () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "path") (EVar "file")) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which resolves back to the gate module itself — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (EIf (EApp (EApp (EApp (EVar "importsBack") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which imports it back — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (ETuple (EListLit) (EApp (EApp (EVar "gateChunks") (EVar "path")) (EVar "ls"))))))))))
(DTypeSig false "importsBack" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "importsBack" ((PVar "resolve") (PVar "file") (PVar "mods0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Followed" (PVar "path") PWild) () (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "file")) (EApp (EVar "go") (EVar "ms")))) (arm PWild () (EApp (EVar "go") (EVar "ms"))))))) (EApp (EVar "go") (EVar "mods0"))))
(DTypeSig false "resolveGateImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "resolveGateImport" ((PVar "root") (PVar "roots") (PVar "deps") (PVar "m")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "readFile") (EVar "p")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "Followed") (EApp (EApp (EVar "relToRoot") (EVar "root")) (EVar "p"))) (EVar "src"))) (arm (PCon "Err" PWild) () (EVar "Unresolvable")))) (arm (PCon "None") () (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (EVar "m"))) (EVar "Elsewhere") (EVar "Unresolvable")))))
(DTypeSig true "relToRoot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relToRoot" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "nativeGradeErrors" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeErrors" ((PVar "root") (PVar "g")) (EIf (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": kind 'native' but its module cannot be read to check process grading: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EVar "dir"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gradeViolations") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "resolveGateImport") (EVar "root")) (EVar "roots")) (EVar "deps")) (EVar "m")))) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "run")) (EVar "src")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "gradeViolations" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gradeViolations" ((PVar "resolve") (PVar "name") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "gateText") (EApp (EVar "joinNl") (EVar "ls"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "gradeChunks") (EVar "resolve")) (EVar "file")) (EVar "ls")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EVar "errs")) (EApp (EApp (EVar "map") (EApp (EVar "siteError") (EVar "name"))) (EApp (EApp (EApp (EVar "ungradedSpawnSites") (EVar "file")) (EVar "gateText")) (EVar "cs")))))))))
(DTypeSig true "nativeGradeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EVar "flatMap") (EApp (EVar "nativeGradeErrors") (EVar "root"))) (EVar "gates")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "entrySearchRoots" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false))))
(DUse false (UseGroup ("tools" "gate_source") ((mem "charAtOr" false) (mem "importedModules" false) (mem "stripComments" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "containsWord" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "endsWith" false) (mem "escStr" false) (mem "filterList" false) (mem "joinNl" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "fromChars" false) (mem "split" false "strSplit") (mem "trim" false) (mem "words" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isDigit" false) (mem "isLowerAscii" false))))
(DTypeSig false "rawSpawnMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "rawSpawnMarkers" () (EListLit (ELit (LString "runVerb")) (ELit (LString "runCommandOk")) (ELit (LString "boundedVerb")) (ELit (LString "boundedVerbSeconds")) (ELit (LString "boundedInTree")) (ELit (LString "runMedaka")) (ELit (LString "checkRunBuild"))))
(DTypeSig false "gradeEvidenceMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gradeEvidenceMarkers" () (EListLit (ELit (LString "binaryRanClean")) (ELit (LString "verdictOf")) (ELit (LString "expectCheckAccept")) (ELit (LString "expectCheckReject")) (ELit (LString "expectVerbExitStartsWith")) (ELit (LString "expectSpawnFails")) (ELit (LString "expectSpawnOk")) (ELit (LString "processFailure")) (ELit (LString "Code /=")) (ELit (LString "Code ==")) (ELit (LString "code /=")) (ELit (LString "code ==")) (ELit (LString "Code}")) (ELit (LString "code}")) (ELit (LString "expectEqual 0 code")) (ELit (LString "expectEqual 1 code"))))
(DTypeSig false "hasOkIntTuple" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasOkIntTuple" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "okIntTupleAt") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "okIntTupleAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntTupleAt" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EVar "i")) (EApp (EApp (EApp (EVar "okIntArmAt") (EVar "cs")) (EVar "n")) (EVar "i"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "okOpenAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "okOpenAt" ((PVar "cs") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "O"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "k")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar " ")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "(")))))
(DTypeSig false "okIntArmAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntArmAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "intLiteralThenComma") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4))))) (EApp (EApp (EApp (EVar "arrowAt") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (ELit (LInt 0)))))))
(DTypeSig false "skipLayout" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipLayout" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " "))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "arrowAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "arrowAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "="))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar ">")))))
(DTypeSig false "closeParen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "closeParen" ((PVar "cs") (PVar "n") (PVar "i0") (PVar "depth0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "depth")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ")"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "depth0"))))
(DTypeSig false "skipStrLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipStrLit" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "intLiteralThenComma" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "intLiteralThenComma" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EApp (EVar "afterIntLiteral") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "afterIntLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "afterIntLiteral" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ",")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "gradesExitName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "gradesExitName" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoLet false false (PVar "inTuples") (EApp (EVar "namesComparedInTuples") (EVar "cs"))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "inTuples")) (EApp (EApp (EVar "comparesName") (EVar "cs")) (EVar "name"))))) (EApp (EVar "exitNames") (EVar "cs"))))))
(DTypeSig false "namesComparedInTuples" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesComparedInTuples" ((PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "verb" (clause () (ELit (LString "expectEqual")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "e"))) (EBinOp "==" (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "i")) (EApp (EVar "stringLength") (EVar "verb"))) (EVar "verb"))) (EBlock (DoLet false false (PVar "after") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "verb")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "literalPartners") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "after"))) (EApp (EVar "go") (EVar "after"))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "literalPartners" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "literalPartners" ((PVar "cs") (PVar "n") (PVar "i")) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "("))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "close") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "close"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "j")) (ELit (LChar "("))) (EListLit) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EApp (EApp (EApp (EVar "tupleParts") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "close") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "tupleParts") (EVar "cs")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "-" (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 1))))) (EApp (EVar "filterList") (ELam ((PTuple (PVar "expected") PWild)) (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "expected")))))) (EApp (EMethodRef "map") (EVar "snd")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tupleParts" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tupleParts" ((PVar "cs") (PVar "from") (PVar "stop")) (ELetGroup ((lgb "part" (clause ((PVar "start") (PVar "i")) (EApp (EVar "trim") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "start")) (EBinOp "-" (EVar "i") (EVar "start")))))) (lgb "go" (clause ((PVar "start") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "stop")) (EListLit (EApp (EApp (EVar "part") (EVar "start")) (EVar "stop"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (arm (PLit (LChar "\"")) () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "stop")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "depth"))) (arm (POr (PLit (LChar "(")) (PLit (LChar "[")) (PLit (LChar "{"))) () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (POr (PLit (LChar ")")) (PLit (LChar "]")) (PLit (LChar "}"))) () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar ",")) ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EBinOp "::" (EApp (EApp (EVar "part") (EVar "start")) (EVar "i")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "from")) (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "exitNames" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exitNames" ((PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i") (PVar "seen")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "seen") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "seen")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EMatch (EApp (EApp (EApp (EVar "exitNameAt") (EVar "cs")) (EVar "n")) (EVar "i")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "omEmpty")))))
(DTypeSig false "exitNameAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exitNameAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "name") (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EVar "n")) (EVar "start")))) (DoLet false false (PVar "close") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "isLowerAscii") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "name")))) (ELit (LChar ",")))) (EApp (EApp (EApp (EApp (EVar "bindsTuple") (EVar "cs")) (EVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 3))) (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 3)))))) (EVar "close"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))
(DTypeSig false "bindsTuple" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "bindsTuple" ((PVar "cs") (PVar "n") (PVar "afterOk") (PVar "close")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "skipClosers") (EVar "cs")) (EVar "n")) (EVar "close"))) (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "<"))) (EBinOp "==" (EVar "next") (ELit (LChar "-")))) (EBinOp "&&" (EBinOp "&&" (EVar "afterOk") (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "/=" (EVar "next") (ELit (LChar "="))))))))
(DTypeSig false "skipClosers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipClosers" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))) (EBinOp "==" (EVar "c") (ELit (LChar ")"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "comparesName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "comparesName" ((PVar "cs") (PVar "name")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "width" (clause () (EApp (EVar "stringLength") (EVar "name")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EVar "width")) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "wordAt") (EVar "i")) (EBinOp "||" (EApp (EVar "comparedAfter") (EBinOp "+" (EVar "i") (EVar "width"))) (EApp (EVar "comparedBefore") (EVar "i")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "first" (clause () (EApp (EApp (EApp (EVar "charAtOr") (EApp (EVar "stringToChars") (EVar "name"))) (EVar "width")) (ELit (LInt 0))))) (lgb "wordAt" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "first")) (EBinOp "==" (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "i")) (EVar "width")) (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (EVar "width")))))))) (lgb "comparedAfter" (clause ((PVar "i")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "}"))) (EApp (EApp (EVar "contains") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "i"))) (ELit (LInt 2)))) (EListLit (ELit (LString "==")) (ELit (LString "/="))))))) (lgb "comparedBefore" (clause ((PVar "i")) (EMatch (EApp (EVar "reverse") (EApp (EVar "words") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 40)))) (ELit (LInt 40))))) (arm (PCons (PVar "op") PWild) ((GBool (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))))) (EVar "True")) (arm (PCons (PVar "expected") (PCons (PVar "verb") PWild)) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "expected"))) (EApp (EApp (EVar "endsWith") (ELit (LString "expectEqual"))) (EVar "verb")))) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "textAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "textAt" ((PVar "cs") (PVar "i") (PVar "width")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "i")) (EBinOp "+" (EVar "i") (EVar "width"))) (EVar "cs"))))
(DTypeSig false "hasGradingEvidence" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasGradingEvidence" ((PVar "text")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EApp (EVar "strContains") (EVar "m")) (EVar "text")))) (EVar "gradeEvidenceMarkers")) (EApp (EVar "hasOkIntTuple") (EVar "text"))) (EApp (EVar "gradesExitName") (EVar "text"))))
(DData Private "GateChunk" () ((variant "GateChunk" (ConNamed (field "file" (TyCon "String")) (field "name" (TyCon "String")) (field "callName" (TyApp (TyCon "Option") (TyCon "String"))) (field "line" (TyCon "Int")) (field "text" (TyCon "String"))))) ())
(DTypeSig false "startsChunk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsChunk" ((PVar "l")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "l"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (DoExpr (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))))))
(DTypeSig false "identPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "identPrefix" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)))))))
(DTypeSig false "identPrefixGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "identPrefixGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "testLabel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "testLabel" ((PVar "l")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "l")) (arm (PCons PWild (PCons (PVar "lbl") (PCons PWild PWild))) () (EApp (EVar "Some") (EVar "lbl"))) (arm PWild () (EVar "None"))))
(DTypeSig false "chunkNames" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "chunkNames" ((PVar "l")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "identPrefix") (EVar "l"))) (DoExpr (EIf (EBinOp "/=" (EVar "h") (ELit (LString "test"))) (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h"))) (EMatch (EApp (EVar "testLabel") (EVar "l")) (arm (PCon "Some" (PVar "lbl")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "test ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "lbl")))) (ELit (LString ""))) (EVar "None"))) (arm (PCon "None") () (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h")))))))))
(DTypeSig false "gateChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk")))))
(DFunDef false "gateChunks" ((PVar "file") (PVar "ls")) (EApp (EVar "foldClauses") (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (ELit (LInt 1)))))
(DTypeSig false "rawChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "rawChunks" (PWild (PList) PWild) (EListLit))
(DFunDef false "rawChunks" ((PVar "file") (PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "not") (EApp (EVar "startsChunk") (EVar "l"))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (EMatch (EApp (EVar "chunkNames") (EVar "l")) (arm (PTuple (PVar "nm") (PVar "cn")) () (EBinOp "::" (ERecordCreate "GateChunk" ((fa "file" (EVar "file")) (fa "name" (EVar "nm")) (fa "callName" (EVar "cn")) (fa "line" (EVar "n")) (fa "text" (EApp (EVar "joinNl") (EBinOp "::" (EVar "l") (EVar "body")))))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "rest")) (EVar "n2"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chunkBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "chunkBody" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "chunkBody" ((PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "startsChunk") (EVar "l")) (ETuple (EListLit) (EBinOp "::" (EVar "l") (EVar "ls")) (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (ETuple (EBinOp "::" (EVar "l") (EVar "body")) (EVar "rest") (EVar "n2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "foldClauses" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))
(DFunDef false "foldClauses" ((PList)) (EListLit))
(DFunDef false "foldClauses" ((PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EVar "foldClauses") (EVar "cs")) (arm (PList) () (EListLit (EVar "c"))) (arm (PCons (PVar "d") (PVar "rest")) () (EIf (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "c") "callName")) (EBinOp "==" (EFieldAccess (EVar "c") "callName") (EFieldAccess (EVar "d") "callName"))) (EBinOp "::" (EVariantUpdate "GateChunk" (EVar "c") ((fa "text" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "text"))) (ELit (LString "")))))) (EVar "rest")) (EBinOp "::" (EVar "c") (EBinOp "::" (EVar "d") (EVar "rest")))))))
(DTypeSig false "liveSpawn" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawn" ((PVar "text")) (EApp (EApp (EVar "anyList") (EVar "liveSpawnLine")) (EApp (EVar "splitNl") (EVar "text"))))
(DTypeSig false "liveSpawnLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawnLine" ((PVar "l")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "liveSpawnAt") (EVar "m")) (EVar "l")))) (EVar "rawSpawnMarkers")))
(DTypeSig false "liveSpawnAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "liveSpawnAt" ((PVar "m") (PVar "l")) (EMatch (EApp (EApp (EVar "strSplit") (EVar "m")) (EVar "l")) (arm (PCons (PVar "before") (PCons PWild PWild)) () (EApp (EVar "not") (EApp (EVar "bindsWildcard") (EVar "before")))) (arm PWild () (EVar "False"))))
(DTypeSig false "bindsWildcard" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "bindsWildcard" ((PVar "prefix")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "prefix"))) (DoExpr (EApp (EApp (EApp (EVar "bindsWildcardGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "bindsWildcardGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "bindsWildcardGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "False") (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "_"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipBlanks") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "j")) (ELit (LChar "="))) (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (ELit (LChar ">")))) (EApp (EApp (EVar "precededByLet") (EVar "cs")) (EVar "i"))) (EVar "True") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanks" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipBlanks" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " ")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanksBack" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipBlanksBack" ((PVar "cs") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar " ")))) (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "precededByLet" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "precededByLet" ((PVar "cs") (PVar "i")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EVar "i"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "l")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "e")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "t")))) (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 3))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 4)))) (EVar "cs")))))))))
(DTypeSig false "ungradedSpawnSites" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "ungradedSpawnSites" ((PVar "gateFile") (PVar "gateText") (PVar "cs")) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "spawningChunk") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "gateReaches") (EVar "gateFile")) (EVar "gateText")) (EVar "cs")) (EVar "c"))))) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "spawnAnswered") (EVar "gateFile")) (EVar "cs")) (EVar "c"))))) (EVar "sites")))))
(DTypeSig false "spawningChunk" (TyFun (TyCon "GateChunk") (TyCon "Bool")))
(DFunDef false "spawningChunk" ((PVar "c")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "name") (ELit (LString "import"))) (EApp (EVar "liveSpawn") (EFieldAccess (EVar "c") "text"))))
(DTypeSig false "gateReaches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool"))))))
(DFunDef false "gateReaches" ((PVar "gateFile") (PVar "gateText") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "c"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relayReaches") (EVar "gateText")) (EVar "c")) (EVar "d")))) (EVar "cs"))))
(DTypeSig false "namedInGateText" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namedInGateText" ((PVar "gateText") (PVar "c")) (EMatch (EFieldAccess (EVar "c") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EVar "gateText")))))
(DTypeSig false "relayReaches" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relayReaches" ((PVar "gateText") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "spawnAnswered" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "spawnAnswered" ((PVar "gateFile") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "c") "text")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "gradesFor") (EVar "c")) (EVar "d")))) (EVar "cs"))) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relaysFor") (EVar "cs")) (EVar "c")) (EVar "d")))) (EVar "cs")))))
(DTypeSig false "relaysFor" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relaysFor" ((PVar "cs") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EVar "False") (EIf (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "gradesFor") (EVar "d")) (EVar "e")))) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "gradesFor" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "gradesFor" ((PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EApp (EVar "namesOther") (EVar "c")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "namesOther" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namesOther" ((PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EFieldAccess (EVar "a") "text")))))
(DTypeSig false "siteError" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "String"))))
(DFunDef false "siteError" ((PVar "name") (PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "c") "line")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "` spawns a process (via runVerb/boundedVerb/boundedInTree/runMedaka/checkRunBuild) but neither it, anything it calls, nor anything calling it reads the exit code or stderr that spawn returned — grade them too, e.g. via compiler_cli_test_support's expectCheck*/expectVerbExitStartsWith*/binaryRanClean or test_process's expectSpawnFails/expectSpawnOkLine, or by comparing the code where it is bound: with `Ok (code, out, _)`, write `expectEqual 0 code`, `expectEqual (0, want) (code, out)`, `code == 0` or `\\{code}` in a compared text, or match `Ok (0, out, _) =>`. A caller or callee one step away counts; one further off does not"))))
(DData Private "ImportTarget" () ((variant "Followed" (ConPos (TyCon "String") (TyCon "String"))) (variant "Elsewhere" (ConPos)) (variant "Unresolvable" (ConPos))) ())
(DTypeSig false "gradeChunks" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "gradeChunks" ((PVar "resolve") (PVar "file") (PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "followImports") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (arm (PTuple (PVar "errs") (PVar "helperChunks")) () (ETuple (EVar "errs") (EBinOp "++" (EApp (EApp (EVar "gateChunks") (EVar "file")) (EVar "ls")) (EVar "helperChunks"))))))
(DTypeSig false "followImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followImports" ((PVar "resolve") (PVar "file") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EApp (EApp (EVar "followOne") (EVar "resolve")) (EVar "file")) (EVar "m")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EMatch (EApp (EVar "go") (EVar "ms")) (arm (PTuple (PVar "errs2") (PVar "cs2")) () (ETuple (EBinOp "++" (EVar "errs") (EVar "errs2")) (EBinOp "++" (EVar "cs") (EVar "cs2")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "followOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followOne" ((PVar "resolve") (PVar "file") (PVar "m")) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Elsewhere") () (ETuple (EListLit) (EListLit))) (arm (PCon "Unresolvable") () (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which names no module file under the gate's own search roots, the stdlib, or a declared dependency — process grading cannot be checked through an import it cannot resolve")))) (EListLit))) (arm (PCon "Followed" (PVar "path") (PVar "src")) () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "path") (EVar "file")) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which resolves back to the gate module itself — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (EIf (EApp (EApp (EApp (EVar "importsBack") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which imports it back — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (ETuple (EListLit) (EApp (EApp (EVar "gateChunks") (EVar "path")) (EVar "ls"))))))))))
(DTypeSig false "importsBack" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "importsBack" ((PVar "resolve") (PVar "file") (PVar "mods0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Followed" (PVar "path") PWild) () (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "file")) (EApp (EVar "go") (EVar "ms")))) (arm PWild () (EApp (EVar "go") (EVar "ms"))))))) (EApp (EVar "go") (EVar "mods0"))))
(DTypeSig false "resolveGateImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "resolveGateImport" ((PVar "root") (PVar "roots") (PVar "deps") (PVar "m")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "readFile") (EVar "p")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "Followed") (EApp (EApp (EVar "relToRoot") (EVar "root")) (EVar "p"))) (EVar "src"))) (arm (PCon "Err" PWild) () (EVar "Unresolvable")))) (arm (PCon "None") () (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (EVar "m"))) (EVar "Elsewhere") (EVar "Unresolvable")))))
(DTypeSig true "relToRoot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relToRoot" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "nativeGradeErrors" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeErrors" ((PVar "root") (PVar "g")) (EIf (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": kind 'native' but its module cannot be read to check process grading: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EVar "dir"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gradeViolations") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "resolveGateImport") (EVar "root")) (EVar "roots")) (EVar "deps")) (EVar "m")))) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "run")) (EVar "src")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "gradeViolations" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gradeViolations" ((PVar "resolve") (PVar "name") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "gateText") (EApp (EVar "joinNl") (EVar "ls"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "gradeChunks") (EVar "resolve")) (EVar "file")) (EVar "ls")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EVar "errs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "siteError") (EVar "name"))) (EApp (EApp (EApp (EVar "ungradedSpawnSites") (EVar "file")) (EVar "gateText")) (EVar "cs")))))))))
(DTypeSig true "nativeGradeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "nativeGradeErrors") (EVar "root"))) (EVar "gates")))
