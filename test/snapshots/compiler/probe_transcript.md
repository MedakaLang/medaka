# META
source_lines=798
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/probe_transcript.mdk — the sentinel-delimited stdout format
-- the native execution engines read back.
--
-- Both native engines — `native_doctest.mdk` (doctests) and
-- `native_test_decls.mdk` (`test "…"` decls) — compile ONE probe binary per
-- file and recover the values it printed.  What they compile is genuinely
-- different (a doctest owns a source expression, a `test "…"` decl owns an
-- `Expr`), which is why neither generates the other's probe.  What they READ is
-- the same thing twice, and that half lives here.
--
-- ── the format ──────────────────────────────────────────────────────────────
-- A printed value can span MANY lines, so the split point cannot be "one line
-- per value".  The probe prints a sentinel line BEFORE each value; a value is
-- every line up to the next sentinel.  A trailing sentinel closes the last
-- value — which is also what makes "complete" decidable: a value is complete
-- iff ANOTHER sentinel followed it.  Without the terminator, a probe killed
-- immediately after printing the final value would be indistinguishable from a
-- clean run, and "this didn't run" would look exactly like "this passed".
--
-- The sentinel PREFIX is per-engine (so one engine's transcript can never be
-- mistaken for the other's) and therefore a parameter here, not a constant.
--
-- ── the nonce ────────────────────────────────────────────────────────────────
-- Each probe uses OS entropy in its prefix so fixed target output cannot
-- accidentally match another run's tags. Native probes embed that token in
-- generated source; it is not a security boundary against a target that reads
-- its process or build files. Test programs retain their ordinary OS effects.
-- Completeness, value decoding and exit checks still belong to each runner.
--
-- ── why a value is printed QUOTED ───────────────────────────────────────────
-- A value's own text is chosen by the program under test, so an unescaped
-- value can spell a sentinel line.  That is not a cosmetic collision: a value
-- containing `<prefix><a later tag>` closes its own chunk early and opens a
-- chunk under someone else's tag, and `lookupChunk` answers with the FIRST
-- match — so the forged chunk beats the genuine one the probe prints later,
-- and one test's operand text decides another test's verdict.  The driver
-- would still be the one judging, but on evidence the probe supplied.
--
-- So a value is never printed raw: the probe prints it through
-- `debugStringLit`, whose output is ONE line, always starts with `"`, and
-- carries no raw newline.  `decodeValue` is the exact inverse.  A quoted value
-- therefore cannot spell a sentinel line whatever it contains.
--
-- Escaping covers the values.  It does not cover what the program under test
-- prints on its own account (a `println` inside a test body lands in the
-- transcript unescaped), so `tagsInOrder` is the second half: the driver knows
-- the exact tag sequence its probe emits, and a transcript that is not that
-- sequence is rejected whole rather than read. These checks prevent ordinary
-- target output and quoted operands from being mistaken for result fields.
--
-- ── the target's own `main` ─────────────────────────────────────────────────
-- Both probes append a synthesized `main` to the target's VERBATIM source, so a target
-- that defines its own would be a duplicate definition.  `renameUserMain` renames the
-- target's top-level `main` definition heads instead: the `main` identifier tokens the
-- lexer places at column 0, which are exactly the clause and signature heads of a
-- top-level binding.  It also turns the renamed binding into a unit function, because a
-- top-level value other than `main` must have an empty effect row.  The rename is
-- located by tokens, never by printing, so every other byte of the target still reaches
-- the backend unchanged, and a `main` inside a comment, a string or a nested binding is
-- left alone.

import frontend.lexer.{
  Token(..),
  tokenizeWithOffsetPairs,
  lineStartsOf,
  offsetToLineColFast,
}
import support.path.{joinPath}
import support.util.{joinNl, listLen, reverseL, splitNl, startsWith}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert}
import string.{contains, indexOf, replaceAll, stripPrefix, trimAscii}
import int as Int
import list.{drop, last, take}

-- One native arm's part of a merged probe (`tools/native_probe.mdk`): the
-- sentinel prefix its transcript is read under, its import lines, its
-- top-level bindings, and the body that prints the transcript.
public export data Section = Section {
  secPrefix : String,
  secImports : List String,
  secDecls : List String,
  secEntry : List String,
}

-- The seed `medaka test` chose for this invocation. A spawned probe or worker
-- inherits the parent's environment and `runCommand` takes no environment of
-- its own, so every spawn site prefixes `env` with these assignments and the
-- whole run shares one MEDAKA_SEED.
export
testSeedRef : Ref (Option Int)
testSeedRef = Ref None

-- The `medaka` a run starts for its workers and probes: the binary the user ran when
-- this process is the `medaka test` CLI, the one caller that adopts a run seed
-- (`test_seed.initTestSeed`), so that the verdicts are that binary's own whatever
-- library [root] holds.  A test or a probe that links this module is not the CLI: its
-- children are the one at the root.
export
runningMedaka : String -> <IO> String
runningMedaka root = match !testSeedRef
  Some _ => executablePath ()
  None => joinPath root "medaka"

-- A policy file as the run read it: the name it was given by, and its text.
public export data PolicySource = PolicySource {
  psFile : String,
  psText : String,
}

-- The policy `medaka test --policy` was given: one per run, as the seed is.  The build
-- of a VM probe is held to it, and a per-file child is given it again.  A child is
-- handed the text and reads no file: a test that has run by then may have written one.
export
testPolicyRef : Ref (Option PolicySource)
testPolicyRef = Ref None

-- The words that open the `medaka test` a run spawns for one file: `test`, or `test
-- --held <file> <text>` for a run held to a policy.  `--held` is read there alone, ahead
-- of the flags, so a caller's own arguments cannot replace the policy of a run.
export
testChildWords : Unit -> List String
testChildWords _ = match !testPolicyRef
  Some policy => ["test", "--held", policy.psFile, policy.psText]
  None => ["test"]

-- The words that open a VM probe build, as the worker (`runVmProbeCmd`) reads
-- them: `build`, or `build-held <file> <text>` for a run held to a policy.  The
-- worker's arguments are positional, so the policy is a word and not a flag.
export
probeBuildWords : Unit -> List String
probeBuildWords _ = match !testPolicyRef
  Some policy => ["build-held", policy.psFile, policy.psText]
  None => ["build"]

export
seedAssignments : Unit -> List String
seedAssignments _ = match !testSeedRef
  Some n => ["MEDAKA_SEED=\{intToString n}"]
  None => []

-- The variable by which a caller asks `medaka test --json` for a record of the
-- run (`tools/test_record.mdk`).
export
testRecordEnv : String
testRecordEnv = "MEDAKA_TEST_RECORD"

-- The assignment that keeps the record this run was asked for from the tests it
-- spawns: a `medaka test` that one of them starts would write its own over it.
-- An empty value asks for none.
recordWithheld : Unit -> <IO> List String
recordWithheld _ = match getEnv testRecordEnv
  None => []
  Some _ => ["\{testRecordEnv}="]

-- Whether a spawned probe or worker gets an empty standard input.  Under
-- `medaka test` it reads the user's, as the program under test would.  `medaka
-- mcp` sets this: its own standard input is the client's request stream.
export
emptyInputRef : Ref Bool
emptyInputRef = Ref False

-- The line a VM probe build prints on standard output for its runner: the
-- token that names the object it wrote (`tools/vm_test_probe.mdk`).
export
builtLine : String -> String
builtLine token = "vm-probe-built \{token}"

-- The token of such a line, or None for any other line.
export
builtToken : String -> Option String
builtToken line = sentTagOf "vm-probe-built " line

-- The arguments of an `env` that runs [assignmentsAndCommand] with the run's seed
-- and without the record this run was asked for.
export
seededWords : List String -> <IO> List String
seededWords assignmentsAndCommand =
  seedAssignments () ++ recordWithheld () ++ assignmentsAndCommand

-- `env` run with [assignmentsAndCommand], as `seededWords` completes it.
export
runUnderSeed : List String -> <IO> Result String (Int, String, String)
runUnderSeed assignmentsAndCommand =
  let words = seededWords assignmentsAndCommand
  let (program, arguments) =
    if !emptyInputRef then
      boundCommand "sh" (["-c", "exec env \"$@\" < /dev/null", "sh"] ++ words)
    else
      boundCommand "env" words
  runCommand program arguments

-- [program] and its [arguments] as a command that dies when this process does,
-- however this one ends, on a system that offers that (Linux, with util-linux).
-- Elsewhere the command as it is, which then outlives a killed run.
export
boundCommand : String -> List String -> (String, List String)
boundCommand program arguments =
  ("sh", ["-c", boundScript, "sh", program] ++ arguments)

boundScript : String
boundScript =
  """
if setpriv --pdeathsig KILL true 2>/dev/null; then
  exec setpriv --pdeathsig KILL "$@"
fi
exec "$@"
"""

-- The seconds a test may run before it is stopped (`--timeout`): one limit per run,
-- as the seed is.
export
testTimeoutRef : Ref (Option Int)
testTimeoutRef = Ref None

-- The last line of the standard error of a program stopped at the limit.
export
timedOutLine : Int -> String
timedOutLine seconds =
  "\{timedOutLead}still running after \{intToString seconds} s (--timeout \{intToString seconds})"

timedOutLead : String
timedOutLead = "medaka test: timed out: "

-- What a report says of a program stopped at the limit, from the line that says why
-- it ended (`abortLine`); `None` for any other end.
export
timedOutText : String -> Option String
timedOutText line = map ("timed out: " ++ _) (stripPrefix timedOutLead line)

-- The tag of a sentinel line under `prefix`, or None for an ordinary output
-- line.
sentTagOf : String -> String -> Option String
sentTagOf prefix line
  | startsWith prefix line =
    Some (stringSlice (stringLength prefix) (stringLength line) line)
  | otherwise = None

export
sentinelLine : String -> String -> String
sentinelLine prefix tag = prefix ++ tag

-- Fold a per-run nonce into an engine's fixed prefix base. Both engines call
-- this identically; only the base differs between them.
export
noncedPrefix : String -> String -> String
noncedPrefix base nonce = "\{base}\{nonce}@@ "

-- The nonce as an identifier fragment, and the probe-local alias built from it.
export
probeNameNonce : String -> String
probeNameNonce nonce = replaceAll "-" "_" nonce

export
runtimeAlias : String -> String
runtimeAlias nonce = "NpRuntime_\{probeNameNonce nonce}"

-- The alias a probe reaches the prelude under, so that nothing the target
-- declares shadows the prelude names the probe's own code writes.
export
coreAlias : String -> String
coreAlias nonce = "NpCore_\{probeNameNonce nonce}"

-- The alias a probe reaches the stdlib's `env` under (`envShimModule`): the
-- runtime catalog does not export `getEnv`, and through the generated
-- dependency a target module named `env` cannot stand in for the stdlib's.
export
envAlias : String -> String
envAlias nonce = "NpEnv_\{probeNameNonce nonce}"

-- Tag of the start chunk for test index `i`.  It is printed BEFORE the body is
-- forced, so a panicking body is named rather than blamed on its predecessor.
export
startTag : Int -> String
startTag i = "\{intToString i}.start"

-- A scratch probe imports the stdlib's `runtime` and `env` through a generated
-- package of this name, written beside the scratch manifest by
-- `scratchProbeManifest`.  It is deliberately separate from the probe's
-- aliases: dependency resolution happens before ordinary module search roots,
-- so a target sibling named `runtime.mdk` cannot supply the probe's printing
-- or RNG externs.
export
runtimeDependencyPrefix : String
runtimeDependencyPrefix = "np_runtime_dep_"

export
runtimeDependencyName : String -> String
runtimeDependencyName nonce =
  runtimeDependencyPrefix ++ replaceAll "-" "_" nonce

-- The generated package's two modules, as an import names them.  Their files
-- (`rt.mdk`, `sys.mdk`) are written by `scratchProbeManifest`, whose names
-- these must match.  They cannot be called `runtime` or `env`: the package's own
-- root is searched before the stdlib, so such a module would import itself.
export
runtimeShimModule : String -> String
runtimeShimModule nonce = runtimeDependencyName nonce ++ ".rt"

export
envShimModule : String -> String
envShimModule nonce = runtimeDependencyName nonce ++ ".sys"

-- A fresh per-invocation token, drawn at driver time.
-- OS entropy keeps protocol tags independent of the program's deterministic
-- random stream. Fixed-width bytes make the textual encoding injective.
export
mintNonce : Unit -> <IO> String
mintNonce _ = nonceBytes (osEntropyBytes 16) 0

tokensRef : Ref (Option (String, (List Token, List (Int, Int))))
tokensRef = Ref None

-- `tokenizeWithOffsetPairs src`, held for the latest source: one probe build
-- asks `freshProbeNonce` and `renameUserMain` about the same target text.
probeTokens : String -> (List Token, List (Int, Int))
probeTokens src = match !tokensRef
  Some (key, toks) if key == src => toks
  _ =>
    let toks = tokenizeWithOffsetPairs src
    tokensRef := Some (src, toks)
    toks

nonceBytes : Array Int -> Int -> String
nonceBytes bytes i =
  if i >= arrayLength bytes then
    ""
  else
    let byte = bytes[i]
    let padding = if byte < 10 then "00" else if byte < 100 then "0" else ""
    padding ++ intToString byte ++ nonceBytes bytes (i + 1)

-- Reserve the entire generated namespace, including aliases. Indexing all
-- occupied suffixes once avoids repeated source scans when many collide.
export
freshProbeNonce : String -> List String -> String -> String
freshProbeNonce nonce prefixes source =
  let (tokens, _) = probeTokens source
  let occupied = occupiedNonceTokens nonce prefixes tokens omEmpty
  let index = freeNonceIndex occupied 0
  if index == 0 then nonce else "\{nonce}_\{intToString index}"

occupiedNonceTokens : String ->
  List String ->
  List Token ->
  OrdMap Unit ->
  OrdMap Unit
occupiedNonceTokens nonce prefixes xs0 occupied0 = go xs0 occupied0
  where
    go [] occupied = occupied
    go ((TIdent name) :: rest) occupied =
      go rest (occupiedNonceName nonce prefixes name occupied)
    go ((TUpper name) :: rest) occupied =
      go rest (occupiedNonceName nonce prefixes name occupied)
    go (_ :: rest) occupied = go rest occupied

occupiedNonceName : String ->
  List String ->
  String ->
  OrdMap Unit ->
  OrdMap Unit
occupiedNonceName nonce xs0 name occupied0 = go xs0 occupied0
  where
    go [] occupied = occupied
    go (prefix :: rest) occupied =
      let stem = prefix ++ nonce
      if startsWith stem name then
        let tail = stringSlice (stringLength stem) (stringLength name) name
        if tail == "" || startsWith "_" tail then
          let used = omInsert "0" () occupied
          let chars = stringToChars tail
          let end = nonceSuffixEnd chars 1
          let digits = if end > 20 then "" else stringSlice 1 end tail
          let next = match Int.parse digits
            Some index => omInsert (intToString index) () used
            None => used
          go rest next
        else
          go rest occupied
      else
        go rest occupied

nonceSuffixEnd : Array Char -> Int -> Int
nonceSuffixEnd chars i =
  if i >= arrayLength chars || i > 20 then
    i
  else
    let char = chars[i]
    if char >= '0' && char <= '9' then nonceSuffixEnd chars (i + 1) else i

freeNonceIndex : OrdMap Unit -> Int -> Int
freeNonceIndex occupied index =
  if omHasKey (intToString index) occupied then
    freeNonceIndex occupied (index + 1)
  else
    index

-- The tag of the terminator both engines print last.
export
endTag : String
endTag = "END"

-- tag, the value's lines, and whether ANOTHER sentinel followed (i.e. the value
-- is complete rather than truncated by an abort).
public export data Chunk = Chunk String (List String) Bool

export
chunksOf : String -> List String -> List Chunk
chunksOf prefix lines = reverseL (chunkScan prefix [] None [] lines)

-- Lines before the FIRST sentinel are dropped: they are whatever the module's
-- own top-level effects printed, not part of any value.
chunkScan : String ->
  List Chunk ->
  Option String ->
  List String ->
  List String ->
  List Chunk
chunkScan _ acc cur curLines [] = closeChunk acc cur curLines False
chunkScan prefix acc cur curLines (l :: rest) = match sentTagOf prefix l
  Some t => chunkScan prefix (closeChunk acc cur curLines True) (Some t) [] rest
  None => match cur
    None => chunkScan prefix acc cur curLines rest
    Some _ => chunkScan prefix acc cur (l :: curLines) rest

closeChunk : List Chunk -> Option String -> List String -> Bool -> List Chunk
closeChunk acc None _ _ = acc
closeChunk acc (Some t) curLines terminated =
  Chunk t (reverseL curLines) terminated :: acc

-- The observed tags must be the tags the probe was generated to print, in
-- order — truncated by an abort is allowed, reordered or inserted is not.  A
-- transcript that fails this carries a sentinel line the generator did not
-- write, so nothing in it can be trusted to belong to the test it names.
export
tagsInOrder : List String -> List Chunk -> Bool
tagsInOrder _ [] = True
tagsInOrder [] (_ :: _) = False
tagsInOrder (e :: es) ((Chunk t _ _) :: cs) = e == t && tagsInOrder es cs

-- ── values, quoted ──────────────────────────────────────────────────────────

export
valuePrintExprWith : String -> String -> String -> String
valuePrintExprWith printer encoder expr = "\{printer} (\{encoder} (\{expr}))"

-- A chunk's lines back to the value that was printed.  Zero lines is the empty
-- value (a doctest smoke example prints nothing but still evaluates); one line
-- is a quoted value; anything else is a transcript the generator cannot have
-- produced.
export
decodeValue : List String -> Option String
decodeValue [] = Some ""
decodeValue (l :: []) = unquoteLit l
decodeValue _ = None

-- The inverse of `debugStringLit` (runtime/medaka_rt.c): a double-quoted body
-- in which `\\ \n \t \r \0 \"` and `\u{h}`, for every other control character,
-- are the only escapes.  Codepoint-indexed while the escaper is byte-oriented,
-- which agrees: every escape it writes is ASCII and every other byte passes
-- through untouched.
--
-- The scan walks an `Array Char` taken once up front rather than indexing the
-- `String` per character: a codepoint index into a UTF-8 string resolves by
-- rescanning from byte 0, so a per-character `stringSlice i (i + 1) s` costs
-- O(n) each and the decode as a whole costs O(n²) — in a value whose length is
-- chosen by the program under test.
unquoteLit : String -> Option String
unquoteLit s =
  let cs = stringToChars s
  let n = arrayLength cs
  if n >= 2
    && arrayGetUnsafe 0 cs == '"'
    && arrayGetUnsafe (n - 1) cs == '"' then
    unquoteScan cs 1 (n - 1) []
  else
    None

unquoteScan : Array Char -> Int -> Int -> List Char -> Option String
unquoteScan cs i0 end acc0 = go i0 acc0
  where
    go i acc
      | i >= end = Some (stringFromChars (arrayFromList (reverseL acc)))
      | arrayGetUnsafe i cs == '\\' =
        if i + 1 >= end then
          None
        else if arrayGetUnsafe (i + 1) cs
          == 'u' then match unicodeEscape cs (i + 2) end
          Some (c, next) => go next (c :: acc)
          None => None
        else match unescapeChar (arrayGetUnsafe (i + 1) cs)
          Some c => go (i + 2) (c :: acc)
          None => None
      | otherwise = go (i + 1) (arrayGetUnsafe i cs :: acc)

-- The character of a `{h}` at index [open], and the index after its brace.
unicodeEscape : Array Char -> Int -> Int -> Option (Char, Int)
unicodeEscape cs open end = do
  close <- find
    (i => arrayGetUnsafe i cs == '}')
    [open..=min (end - 1) (open + 7)]
  digits <- stripPrefix "{" (stringFromChars (slice cs open close))
  code <- Int.parseRadix 16 digits
  c <- charFromCode code
  Some (c, close + 1)

unescapeChar : Char -> Option Char
unescapeChar 'n' = Some '\n'
unescapeChar 't' = Some '\t'
unescapeChar 'r' = Some '\r'
unescapeChar '0' = Some '\0'
unescapeChar '\\' = Some '\\'
unescapeChar '"' = Some '"'
unescapeChar _ = None

export
lookupChunk : String -> List Chunk -> Option Chunk
lookupChunk _ [] = None
lookupChunk tag ((Chunk t ls done) :: rest)
  | t == tag = Some (Chunk t ls done)
  | otherwise = lookupChunk tag rest

-- ── resuming ────────────────────────────────────────────────────────────────
-- A panic cannot be caught, so a probe's entry is a chain of runners, one per item,
-- entered at the item its program arguments name.  When a run ends inside item j
-- and items remain, the driver runs the same compiled probe again from item j + 1:
-- one item that ends the process does not take the rest of the file with it.  An
-- argument rather than an environment variable, because `args` performs no effect a
-- policy would have to grant.

-- What a run of the probe with the given program arguments came to: its exit
-- code, its standard output and its standard error.
export type ProbeRun = List String -> <IO> Result String (Int, String, String)

-- The program arguments of a run that starts at item [i].
resumeArguments : Int -> List String
resumeArguments i = [intToString i]

-- The lines of an entry that calls [runner] of the item its program arguments
-- name, or of item [first] when they name none of the [count] - 1 later ones.
export
entryArms : (Int -> String) -> Int -> Int -> List String
entryArms runner first count =
  map
      (i => "    [\"\{intToString i}\"] => \{runner i} ()")
      [first + 1..first + count]
    ++ ["    _ => \{runner first} ()"]

-- The results of the run [ran] over the items from number [first] on, with every
-- item after one the run ended in taken from a further run, through [rerun],
-- that starts at the next item.  [read] reads one run back as one result per
-- item, with the number of the item the run ended in when one had started and
-- not finished.  A further run that cannot be read leaves the items it would
-- have run as this run reported them.
export
resumeAfter : (Int -> List a -> (Int, String, String) -> Result e (List b, Option Int)) ->
  Int ->
  List a ->
  (Int, String, String) ->
  ProbeRun ->
  <IO> Result e (List b)
resumeAfter read first0 items0 ran0 rerun = go first0 items0 ran0
  where
    go first items ran = do
      (results, ended) <- read first items ran
      match ended
        Some j if j - first + 1 < listLen items =>
          let done = j - first + 1
          let notRun = drop done results
          let rest = match rerun (resumeArguments (j + 1))
            Err _ => notRun
            Ok again => resultOr notRun (go (j + 1) (drop done items) again)
          Ok (take done results ++ rest)
        _ => Ok results

-- The probe's stderr, reduced to the one line worth quoting in an abort note.
firstNonEmptyLine : List String -> String
firstNonEmptyLine [] = ""
firstNonEmptyLine (l :: rest)
  | trimAscii l == "" = firstNonEmptyLine rest
  | otherwise = trimAscii l

-- The line of an aborted child's stderr that says why it died.  When the child
-- aborted itself, the runtime's one-line abort message ends its stderr, so the
-- last line holding the marker is it and a body's earlier marker-shaped line is
-- not.  A child killed from outside has no abort line to find, and the first
-- line that is not blank stands in.
export
abortLine : List String -> String
abortLine stderrLines = match last stderrLines
  Some line if startsWith timedOutLead line => line
  _ =>
    match (last
      (filter (line => isSome (indexOf "runtime error [E-" line)) stderrLines))
      Some line => trimAscii line
      None => firstNonEmptyLine stderrLines

-- What a target's own top-level `main` is renamed to inside a probe.  It is
-- a unit function, not a value: a top-level value other than `main` must have
-- an empty effect row, and the target's `main` may perform effects.  Nothing
-- in a probe calls it, so dead-code elimination drops it.
userMainName : String
userMainName = "__probe_user_main__"

-- `userMainName`, or the first `userMainName` with a number after it that [src]
-- has nowhere.
freshMainName : String -> String
freshMainName src
  | contains userMainName src = go 2
  | otherwise = userMainName
  where
    go n =
      let name = "\{userMainName}\{intToString n}"
      if contains name src then go (n + 1) else name

-- `src` with its top-level `main` turned into a unit function `m`, named by
-- `freshMainName`: a clause head `main ...` becomes `m () ...`, and
-- `main : T` becomes `m : Unit -> T` with the `Unit ->` right after
-- the colon wherever the signature's lines break.  `src` itself when it
-- defines no top-level `main`.
renameUserMain : String -> String
renameUserMain src =
  let starts = lineStartsOf src
  let (toks, spans) = probeTokens src
  match mainHeads starts toks spans
    [] => blankShebang src
    heads =>
      blankShebang
        (joinNl
          (applyEdits
            (freshMainName src)
            1
            (flatMap headEdits heads)
            (splitNl src)))

-- Where a probe holds the target's source: the probe line the target's first
-- line is on, how many lines the target has, and the regions that reprint a
-- declaration of the target.  The copy keeps every line of the target
-- (`renameUserMain`), so a probe line inside it is a line of the target.
public export data Splice = Splice Int Int (List Region) deriving (Eq, Debug)

-- A stretch of the probe that reprints a declaration of the target whose body
-- is reachable only as an `Expr`, such as a test's, or an example of a doc
-- comment: its first probe line, its line count, the target line it is on, and
-- what it is ("test", "property", "doctest").  The reprint does not keep the
-- target's layout, so a probe line inside it names that line and no column.
public export data Region = Region Int Int Int String deriving (Eq, Debug)

-- The splice of a probe that holds no copy of the target.
export
noSplice : Splice
noSplice = Splice 0 0 []

-- [splice] with [regions] as well.
export
withRegions : Splice -> List Region -> Splice
withRegions (Splice first count regions) more =
  Splice first count (regions ++ more)

-- The probe line the sections' declarations start on: after the target and
-- the blank line `withTarget` writes after it.
export
declsStart : Splice -> Int
declsStart (Splice first count _) = first + count + 1

-- How many probe lines [decls] take once joined, one per line.
export
linesIn : List String -> Int
linesIn decls = sum (map (d => listLen (splitNl d)) decls)

-- The target line and kind of the declaration whose reprint holds probe line
-- [line].
export
regionLine : Splice -> Int -> Option (Int, String)
regionLine (Splice _ _ regions) line =
  map
    ((Region _ _ source kind) => (source, kind))
    (find
      ((Region first count _ _) => line >= first && line < first + count)
      regions)

-- The regions of [decls], joined one per line from probe line [start], that
-- reprint a declaration of the target: those [lineOf] gives a target line,
-- each of kind [kind].
export
declRegions : String ->
  (String -> Option Int) ->
  Int ->
  List String ->
  List Region
declRegions kind lineOf = go
  where
    go _ [] = []
    go start (d :: rest) =
      let count = linesIn [d]
      let more = go (start + count) rest
      match lineOf d
        Some line => Region start count line kind :: more
        None => more

-- A probe's first lines: [header], a blank line, the target's source with its
-- own `main` renamed, and a blank line.
export
withTarget : List String -> String -> List String
withTarget header src = header ++ ["", renameUserMain src, ""]

-- Where `withTarget header src` puts the target.
export
spliceAfter : List String -> String -> Splice
spliceAfter header src = Splice (listLen header + 2) (listLen (splitNl src)) []

-- The target's line that probe line [line] is, when the probe's copy of the
-- target holds that line.
export
spliceLine : Splice -> Int -> Option Int
spliceLine (Splice first count _) line
  | line >= first && line < first + count = Some (line - first + 1)
  | otherwise = None

-- A `#!` line is only valid at offset 0 of a file, and a probe puts its own
-- lines in front of the target, so the line is emptied (its newline and every
-- later line number kept).
blankShebang : String -> String
blankShebang src
  | startsWith "#!" src = match splitNl src
    _ :: rest => joinNl ("" :: rest)
    [] => src
  | otherwise = src

-- A column-0 `main` head, by its 1-based line.
data MainHead =
  | DefHead Int
  -- The line and column of the signature's `:`.
  | SigHead Int Int Int

-- One line's rewrite: the column-0 `main` renamed, followed by a suffix; or
-- ` Unit ->` inserted after the colon at a column.
data HeadEdit = RenameMain Int String | UnitArg Int Int

editLine : HeadEdit -> Int
editLine (RenameMain line _) = line
editLine (UnitArg line _) = line

-- On a line holding both, the insertion comes first, so its column still
-- counts from the original `main`.
headEdits : MainHead -> List HeadEdit
headEdits (DefHead line) = [RenameMain line " ()"]
headEdits (SigHead line colonLine col) =
  [UnitArg colonLine col, RenameMain line ""]

-- The heads, ascending, of every `main` identifier token that starts at
-- column 0.
mainHeads : Array Int -> List Token -> List (Int, Int) -> List MainHead
mainHeads starts ((TIdent "main") :: toks) ((off, _) :: spans) =
  match offsetToLineColFast starts off
    (line, 0) =>
      classifyHead starts line toks spans :: mainHeads starts toks spans
    _ => mainHeads starts toks spans
mainHeads starts (_ :: toks) (_ :: spans) = mainHeads starts toks spans
mainHeads _ _ _ = []

-- The head on `line`, from the first token after its `main` that is not
-- layout: a colon starts a signature, anything else a clause.
classifyHead : Array Int -> Int -> List Token -> List (Int, Int) -> MainHead
classifyHead starts line xs0 xs1 = go xs0 xs1
  where
    go (TColon :: _) ((off, _) :: _) = match offsetToLineColFast starts off
      (colonLine, col) => SigHead line colonLine col
    go (tok :: toks) (_ :: spans)
      | isLayout tok = go toks spans
      | otherwise = DefHead line
    go _ _ = DefHead line

isLayout : Token -> Bool
isLayout TNewline = True
isLayout TIndent = True
isLayout TDedent = True
isLayout _ = False

-- [lines0] numbered from [first]; each line takes the edits on it in list
-- order, a `main` renamed [name].
applyEdits : String -> Int -> List HeadEdit -> List String -> List String
applyEdits name first edits0 lines0 = go first edits0 lines0
  where
    go _ [] lines = lines
    go _ _ [] = []
    go n edits (l :: ls) =
      let edited =
        fold
          (acc e => if editLine e == n then applyEdit name e acc else acc)
          l
          edits
      edited :: go (n + 1) (filter (e => editLine e > n) edits) ls

applyEdit : String -> HeadEdit -> String -> String
applyEdit name (RenameMain _ suffix) l =
  "\{name}\{suffix}\{stringSlice (stringLength "main") (stringLength l) l}"
applyEdit _ (UnitArg _ col) l =
  "\{stringSlice 0 (col + 1) l} Unit ->\{stringSlice (col + 1) (stringLength l) l}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false) (mem "lineStartsOf" false) (mem "offsetToLineColFast" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false) (mem "reverseL" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "indexOf" false) (mem "replaceAll" false) (mem "stripPrefix" false) (mem "trimAscii" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "take" false))))
(DData Public "Section" () ((variant "Section" (ConNamed (field "secPrefix" (TyCon "String")) (field "secImports" (TyApp (TyCon "List") (TyCon "String"))) (field "secDecls" (TyApp (TyCon "List") (TyCon "String"))) (field "secEntry" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "testSeedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "testSeedRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "runningMedaka" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "runningMedaka" ((PVar "root")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))))
(DData Public "PolicySource" () ((variant "PolicySource" (ConNamed (field "psFile" (TyCon "String")) (field "psText" (TyCon "String"))))) ())
(DTypeSig true "testPolicyRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "PolicySource"))))
(DFunDef false "testPolicyRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "testChildWords" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testChildWords" (PWild) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" (PVar "policy")) () (EListLit (ELit (LString "test")) (ELit (LString "--held")) (EFieldAccess (EVar "policy") "psFile") (EFieldAccess (EVar "policy") "psText"))) (arm (PCon "None") () (EListLit (ELit (LString "test"))))))
(DTypeSig true "probeBuildWords" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "probeBuildWords" (PWild) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" (PVar "policy")) () (EListLit (ELit (LString "build-held")) (EFieldAccess (EVar "policy") "psFile") (EFieldAccess (EVar "policy") "psText"))) (arm (PCon "None") () (EListLit (ELit (LString "build"))))))
(DTypeSig true "seedAssignments" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "seedAssignments" (PWild) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SEED=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "testRecordEnv" (TyCon "String"))
(DFunDef false "testRecordEnv" () (ELit (LString "MEDAKA_TEST_RECORD")))
(DTypeSig false "recordWithheld" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "recordWithheld" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "testRecordEnv")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "testRecordEnv"))) (ELit (LString "=")))))))
(DTypeSig true "emptyInputRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "emptyInputRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "builtLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "builtLine" ((PVar "token")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm-probe-built ")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString ""))))
(DTypeSig true "builtToken" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "builtToken" ((PVar "line")) (EApp (EApp (EVar "sentTagOf") (ELit (LString "vm-probe-built "))) (EVar "line")))
(DTypeSig true "seededWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "seededWords" ((PVar "assignmentsAndCommand")) (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EApp (EVar "recordWithheld") (ELit LUnit))) (EVar "assignmentsAndCommand")))
(DTypeSig true "runUnderSeed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))
(DFunDef false "runUnderSeed" ((PVar "assignmentsAndCommand")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "seededWords") (EVar "assignmentsAndCommand"))) (DoLet false false (PTuple (PVar "program") (PVar "arguments")) (EIf (EUnOp "!" (EVar "emptyInputRef")) (EApp (EApp (EVar "boundCommand") (ELit (LString "sh"))) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "exec env \"$@\" < /dev/null")) (ELit (LString "sh"))) (EVar "words"))) (EApp (EApp (EVar "boundCommand") (ELit (LString "env"))) (EVar "words")))) (DoExpr (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "arguments")))))
(DTypeSig true "boundCommand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "boundCommand" ((PVar "program") (PVar "arguments")) (ETuple (ELit (LString "sh")) (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "boundScript") (ELit (LString "sh")) (EVar "program")) (EVar "arguments"))))
(DTypeSig false "boundScript" (TyCon "String"))
(DFunDef false "boundScript" () (ELit (LString "if setpriv --pdeathsig KILL true 2>/dev/null; then\n  exec setpriv --pdeathsig KILL \"$@\"\nfi\nexec \"$@\"\n")))
(DTypeSig true "testTimeoutRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "testTimeoutRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "timedOutLine" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "timedOutLine" ((PVar "seconds")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "timedOutLead"))) (ELit (LString "still running after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seconds")))) (ELit (LString " s (--timeout "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seconds")))) (ELit (LString ")"))))
(DTypeSig false "timedOutLead" (TyCon "String"))
(DFunDef false "timedOutLead" () (ELit (LString "medaka test: timed out: ")))
(DTypeSig true "timedOutText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "timedOutText" ((PVar "line")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "timed out: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "stripPrefix") (EVar "timedOutLead")) (EVar "line"))))
(DTypeSig false "sentTagOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sentTagOf" ((PVar "prefix") (PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "line")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sentinelLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "sentinelLine" ((PVar "prefix") (PVar "tag")) (EBinOp "++" (EVar "prefix") (EVar "tag")))
(DTypeSig true "noncedPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "noncedPrefix" ((PVar "base") (PVar "nonce")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "nonce"))) (ELit (LString "@@ "))))
(DTypeSig true "probeNameNonce" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "probeNameNonce" ((PVar "nonce")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "-"))) (ELit (LString "_"))) (EVar "nonce")))
(DTypeSig true "runtimeAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimeAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpRuntime_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "coreAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "coreAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpCore_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "envAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "envAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpEnv_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "startTag" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "startTag" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ".start"))))
(DTypeSig true "runtimeDependencyPrefix" (TyCon "String"))
(DFunDef false "runtimeDependencyPrefix" () (ELit (LString "np_runtime_dep_")))
(DTypeSig true "runtimeDependencyName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimeDependencyName" ((PVar "nonce")) (EBinOp "++" (EVar "runtimeDependencyPrefix") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "-"))) (ELit (LString "_"))) (EVar "nonce"))))
(DTypeSig true "runtimeShimModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimeShimModule" ((PVar "nonce")) (EBinOp "++" (EApp (EVar "runtimeDependencyName") (EVar "nonce")) (ELit (LString ".rt"))))
(DTypeSig true "envShimModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "envShimModule" ((PVar "nonce")) (EBinOp "++" (EApp (EVar "runtimeDependencyName") (EVar "nonce")) (ELit (LString ".sys"))))
(DTypeSig true "mintNonce" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "mintNonce" (PWild) (EApp (EApp (EVar "nonceBytes") (EApp (EVar "osEntropyBytes") (ELit (LInt 16)))) (ELit (LInt 0))))
(DTypeSig false "tokensRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "tokensRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "probeTokens" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "probeTokens" ((PVar "src")) (EMatch (EUnOp "!" (EVar "tokensRef")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "toks"))) ((GBool (EBinOp "==" (EVar "key") (EVar "src")))) (EVar "toks")) (arm PWild () (EBlock (DoLet false false (PVar "toks") (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokensRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "toks"))))) (DoExpr (EVar "toks"))))))
(DTypeSig false "nonceBytes" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "nonceBytes" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "bytes"))) (ELit (LString "")) (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "$core.index") (EVar "bytes")) (EVar "i"))) (DoLet false false (PVar "padding") (EIf (EBinOp "<" (EVar "byte") (ELit (LInt 10))) (ELit (LString "00")) (EIf (EBinOp "<" (EVar "byte") (ELit (LInt 100))) (ELit (LString "0")) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "padding") (EApp (EVar "intToString") (EVar "byte"))) (EApp (EApp (EVar "nonceBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig true "freshProbeNonce" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "freshProbeNonce" ((PVar "nonce") (PVar "prefixes") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "tokens") PWild) (EApp (EVar "probeTokens") (EVar "source"))) (DoLet false false (PVar "occupied") (EApp (EApp (EApp (EApp (EVar "occupiedNonceTokens") (EVar "nonce")) (EVar "prefixes")) (EVar "tokens")) (EVar "omEmpty"))) (DoLet false false (PVar "index") (EApp (EApp (EVar "freeNonceIndex") (EVar "occupied")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EVar "index") (ELit (LInt 0))) (EVar "nonce") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "nonce"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString "")))))))
(DTypeSig false "occupiedNonceTokens" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "occupiedNonceTokens" ((PVar "nonce") (PVar "prefixes") (PVar "xs0") (PVar "occupied0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "occupied")) (EVar "occupied")) (clause ((PCons (PCon "TIdent" (PVar "name")) (PVar "rest")) (PVar "occupied")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "occupiedNonceName") (EVar "nonce")) (EVar "prefixes")) (EVar "name")) (EVar "occupied")))) (clause ((PCons (PCon "TUpper" (PVar "name")) (PVar "rest")) (PVar "occupied")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "occupiedNonceName") (EVar "nonce")) (EVar "prefixes")) (EVar "name")) (EVar "occupied")))) (clause ((PCons PWild (PVar "rest")) (PVar "occupied")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "occupied"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "occupied0"))))
(DTypeSig false "occupiedNonceName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "occupiedNonceName" ((PVar "nonce") (PVar "xs0") (PVar "name") (PVar "occupied0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "occupied")) (EVar "occupied")) (clause ((PCons (PVar "prefix") (PVar "rest")) (PVar "occupied")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EVar "prefix") (EVar "nonce"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "name")) (EBlock (DoLet false false (PVar "tail") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "stem"))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "tail") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "_"))) (EVar "tail"))) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "0"))) (ELit LUnit)) (EVar "occupied"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "tail"))) (DoLet false false (PVar "end") (EApp (EApp (EVar "nonceSuffixEnd") (EVar "chars")) (ELit (LInt 1)))) (DoLet false false (PVar "digits") (EIf (EBinOp ">" (EVar "end") (ELit (LInt 20))) (ELit (LString "")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EVar "end")) (EVar "tail")))) (DoLet false false (PVar "next") (EMatch (EApp (EVar "Int.parse") (EVar "digits")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "index"))) (ELit LUnit)) (EVar "used"))) (arm (PCon "None") () (EVar "used")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "next")))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "occupied"))))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "occupied")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "occupied0"))))
(DTypeSig false "nonceSuffixEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nonceSuffixEnd" ((PVar "chars") (PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EBinOp ">" (EVar "i") (ELit (LInt 20)))) (EVar "i") (EBlock (DoLet false false (PVar "char") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "char") (ELit (LChar "0"))) (EBinOp "<=" (EVar "char") (ELit (LChar "9")))) (EApp (EApp (EVar "nonceSuffixEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))))
(DTypeSig false "freeNonceIndex" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "freeNonceIndex" ((PVar "occupied") (PVar "index")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "index"))) (EVar "occupied")) (EApp (EApp (EVar "freeNonceIndex") (EVar "occupied")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "index")))
(DTypeSig true "endTag" (TyCon "String"))
(DFunDef false "endTag" () (ELit (LString "END")))
(DData Public "Chunk" () ((variant "Chunk" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))) ())
(DTypeSig true "chunksOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Chunk")))))
(DFunDef false "chunksOf" ((PVar "prefix") (PVar "lines")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EListLit)) (EVar "None")) (EListLit)) (EVar "lines"))))
(DTypeSig false "chunkScan" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Chunk"))))))))
(DFunDef false "chunkScan" (PWild (PVar "acc") (PVar "cur") (PVar "curLines") (PList)) (EApp (EApp (EApp (EApp (EVar "closeChunk") (EVar "acc")) (EVar "cur")) (EVar "curLines")) (EVar "False")))
(DFunDef false "chunkScan" ((PVar "prefix") (PVar "acc") (PVar "cur") (PVar "curLines") (PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EApp (EVar "sentTagOf") (EVar "prefix")) (EVar "l")) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EApp (EApp (EApp (EApp (EVar "closeChunk") (EVar "acc")) (EVar "cur")) (EVar "curLines")) (EVar "True"))) (EApp (EVar "Some") (EVar "t"))) (EListLit)) (EVar "rest"))) (arm (PCon "None") () (EMatch (EVar "cur") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EVar "acc")) (EVar "cur")) (EVar "curLines")) (EVar "rest"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EVar "acc")) (EVar "cur")) (EBinOp "::" (EVar "l") (EVar "curLines"))) (EVar "rest")))))))
(DTypeSig false "closeChunk" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Chunk")))))))
(DFunDef false "closeChunk" ((PVar "acc") (PCon "None") PWild PWild) (EVar "acc"))
(DFunDef false "closeChunk" ((PVar "acc") (PCon "Some" (PVar "t")) (PVar "curLines") (PVar "terminated")) (EBinOp "::" (EApp (EApp (EApp (EVar "Chunk") (EVar "t")) (EApp (EVar "reverseL") (EVar "curLines"))) (EVar "terminated")) (EVar "acc")))
(DTypeSig true "tagsInOrder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyCon "Bool"))))
(DFunDef false "tagsInOrder" (PWild (PList)) (EVar "True"))
(DFunDef false "tagsInOrder" ((PList) (PCons PWild PWild)) (EVar "False"))
(DFunDef false "tagsInOrder" ((PCons (PVar "e") (PVar "es")) (PCons (PCon "Chunk" (PVar "t") PWild PWild) (PVar "cs"))) (EBinOp "&&" (EBinOp "==" (EVar "e") (EVar "t")) (EApp (EApp (EVar "tagsInOrder") (EVar "es")) (EVar "cs"))))
(DTypeSig true "valuePrintExprWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "valuePrintExprWith" ((PVar "printer") (PVar "encoder") (PVar "expr")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "printer"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "encoder"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "expr"))) (ELit (LString "))"))))
(DTypeSig true "decodeValue" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "decodeValue" ((PList)) (EApp (EVar "Some") (ELit (LString ""))))
(DFunDef false "decodeValue" ((PCons (PVar "l") (PList))) (EApp (EVar "unquoteLit") (EVar "l")))
(DFunDef false "decodeValue" (PWild) (EVar "None"))
(DTypeSig false "unquoteLit" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unquoteLit" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "\"")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "\"")))) (EApp (EApp (EApp (EApp (EVar "unquoteScan") (EVar "cs")) (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit)) (EVar "None")))))
(DTypeSig false "unquoteScan" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "unquoteScan" ((PVar "cs") (PVar "i0") (PVar "end") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EApp (EVar "Some") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverseL") (EVar "acc"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "end")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "u"))) (EMatch (EApp (EApp (EApp (EVar "unicodeEscape") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "end")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "next"))) () (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "::" (EVar "c") (EVar "acc")))) (arm (PCon "None") () (EVar "None"))) (EMatch (EApp (EVar "unescapeChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs"))) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EVar "c") (EVar "acc")))) (arm (PCon "None") () (EVar "None"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "unicodeEscape" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "unicodeEscape" ((PVar "cs") (PVar "open") (PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "}"))))) (ERangeList (EVar "open") (EApp (EApp (EVar "min") (EBinOp "-" (EVar "end") (ELit (LInt 1)))) (EBinOp "+" (EVar "open") (ELit (LInt 7)))) true))) (ELam ((PVar "close")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "{"))) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "slice") (EVar "cs")) (EVar "open")) (EVar "close"))))) (ELam ((PVar "digits")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (EVar "digits"))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "charFromCode") (EVar "code"))) (ELam ((PVar "c")) (EApp (EVar "Some") (ETuple (EVar "c") (EBinOp "+" (EVar "close") (ELit (LInt 1))))))))))))))
(DTypeSig false "unescapeChar" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "unescapeChar" ((PLit (LChar "n"))) (EApp (EVar "Some") (ELit (LChar "\n"))))
(DFunDef false "unescapeChar" ((PLit (LChar "t"))) (EApp (EVar "Some") (ELit (LChar "\t"))))
(DFunDef false "unescapeChar" ((PLit (LChar "r"))) (EApp (EVar "Some") (ELit (LChar "\r"))))
(DFunDef false "unescapeChar" ((PLit (LChar "0"))) (EApp (EVar "Some") (ELit (LChar "\0"))))
(DFunDef false "unescapeChar" ((PLit (LChar "\\"))) (EApp (EVar "Some") (ELit (LChar "\\"))))
(DFunDef false "unescapeChar" ((PLit (LChar "\""))) (EApp (EVar "Some") (ELit (LChar "\""))))
(DFunDef false "unescapeChar" (PWild) (EVar "None"))
(DTypeSig true "lookupChunk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "Option") (TyCon "Chunk")))))
(DFunDef false "lookupChunk" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupChunk" ((PVar "tag") (PCons (PCon "Chunk" (PVar "t") (PVar "ls") (PVar "done")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "t") (EVar "tag")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Chunk") (EVar "t")) (EVar "ls")) (EVar "done"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupChunk") (EVar "tag")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeAlias true "ProbeRun" () (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))
(DTypeSig false "resumeArguments" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "resumeArguments" ((PVar "i")) (EListLit (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "entryArms" (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "entryArms" ((PVar "runner") (PVar "first") (PVar "count")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    [\"")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "\"] => "))) (EApp (EVar "$core.display") (EApp (EVar "runner") (EVar "i")))) (ELit (LString " ()"))))) (ERangeList (EBinOp "+" (EVar "first") (ELit (LInt 1))) (EBinOp "+" (EVar "first") (EVar "count")) false)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    _ => ")) (EApp (EVar "$core.display") (EApp (EVar "runner") (EVar "first")))) (ELit (LString " ()"))))))
(DTypeSig true "resumeAfter" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyTuple (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "Option") (TyCon "Int"))))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyFun (TyCon "ProbeRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "List") (TyVar "b"))))))))))
(DFunDef false "resumeAfter" ((PVar "read") (PVar "first0") (PVar "items0") (PVar "ran0") (PVar "rerun")) (ELetGroup ((lgb "go" (clause ((PVar "first") (PVar "items") (PVar "ran")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "read") (EVar "first")) (EVar "items")) (EVar "ran"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "results") (PVar "ended")) () (EMatch (EVar "ended") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp "<" (EBinOp "+" (EBinOp "-" (EVar "j") (EVar "first")) (ELit (LInt 1))) (EApp (EVar "listLen") (EVar "items"))))) (EBlock (DoLet false false (PVar "done") (EBinOp "+" (EBinOp "-" (EVar "j") (EVar "first")) (ELit (LInt 1)))) (DoLet false false (PVar "notRun") (EApp (EApp (EVar "drop") (EVar "done")) (EVar "results"))) (DoLet false false (PVar "rest") (EMatch (EApp (EVar "rerun") (EApp (EVar "resumeArguments") (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EVar "notRun")) (arm (PCon "Ok" (PVar "again")) () (EApp (EApp (EVar "resultOr") (EVar "notRun")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EApp (EApp (EVar "drop") (EVar "done")) (EVar "items"))) (EVar "again")))))) (DoExpr (EApp (EVar "Ok") (EBinOp "++" (EApp (EApp (EVar "take") (EVar "done")) (EVar "results")) (EVar "rest")))))) (arm PWild () (EApp (EVar "Ok") (EVar "results"))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "first0")) (EVar "items0")) (EVar "ran0"))))
(DTypeSig false "firstNonEmptyLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstNonEmptyLine" ((PList)) (ELit (LString "")))
(DFunDef false "firstNonEmptyLine" ((PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "l")) (ELit (LString ""))) (EApp (EVar "firstNonEmptyLine") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EVar "trimAscii") (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "abortLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "abortLine" ((PVar "stderrLines")) (EMatch (EApp (EVar "last") (EVar "stderrLines")) (arm (PCon "Some" (PVar "line")) ((GBool (EApp (EApp (EVar "startsWith") (EVar "timedOutLead")) (EVar "line")))) (EVar "line")) (arm PWild () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "filter") (ELam ((PVar "line")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "runtime error [E-"))) (EVar "line"))))) (EVar "stderrLines"))) (arm (PCon "Some" (PVar "line")) () (EApp (EVar "trimAscii") (EVar "line"))) (arm (PCon "None") () (EApp (EVar "firstNonEmptyLine") (EVar "stderrLines")))))))
(DTypeSig false "userMainName" (TyCon "String"))
(DFunDef false "userMainName" () (ELit (LString "__probe_user_main__")))
(DTypeSig false "freshMainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "freshMainName" ((PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "userMainName"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "src")) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "name"))))))) (EIf (EApp (EApp (EVar "contains") (EVar "userMainName")) (EVar "src")) (EApp (EVar "go") (ELit (LInt 2))) (EIf (EVar "otherwise") (EVar "userMainName") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "renameUserMain" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "renameUserMain" ((PVar "src")) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStartsOf") (EVar "src"))) (DoLet false false (PTuple (PVar "toks") (PVar "spans")) (EApp (EVar "probeTokens") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")) (arm (PList) () (EApp (EVar "blankShebang") (EVar "src"))) (arm (PVar "heads") () (EApp (EVar "blankShebang") (EApp (EVar "joinNl") (EApp (EApp (EApp (EApp (EVar "applyEdits") (EApp (EVar "freshMainName") (EVar "src"))) (ELit (LInt 1))) (EApp (EApp (EVar "flatMap") (EVar "headEdits")) (EVar "heads"))) (EApp (EVar "splitNl") (EVar "src"))))))))))
(DData Public "Splice" () ((variant "Splice" (ConPos (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Region"))))) ())
(DImpl true "Eq" ((TyCon "Splice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Splice" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Splice" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Splice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Splice" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Splice ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "Region" () ((variant "Region" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Region")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Region" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "Region" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "Region")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Region" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Region ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "noSplice" (TyCon "Splice"))
(DFunDef false "noSplice" () (EApp (EApp (EApp (EVar "Splice") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DTypeSig true "withRegions" (TyFun (TyCon "Splice") (TyFun (TyApp (TyCon "List") (TyCon "Region")) (TyCon "Splice"))))
(DFunDef false "withRegions" ((PCon "Splice" (PVar "first") (PVar "count") (PVar "regions")) (PVar "more")) (EApp (EApp (EApp (EVar "Splice") (EVar "first")) (EVar "count")) (EBinOp "++" (EVar "regions") (EVar "more"))))
(DTypeSig true "declsStart" (TyFun (TyCon "Splice") (TyCon "Int")))
(DFunDef false "declsStart" ((PCon "Splice" (PVar "first") (PVar "count") PWild)) (EBinOp "+" (EBinOp "+" (EVar "first") (EVar "count")) (ELit (LInt 1))))
(DTypeSig true "linesIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "linesIn" ((PVar "decls")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "d"))))) (EVar "decls"))))
(DTypeSig true "regionLine" (TyFun (TyCon "Splice") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "regionLine" ((PCon "Splice" PWild PWild (PVar "regions")) (PVar "line")) (EApp (EApp (EVar "map") (ELam ((PCon "Region" PWild PWild (PVar "source") (PVar "kind"))) (ETuple (EVar "source") (EVar "kind")))) (EApp (EApp (EVar "find") (ELam ((PCon "Region" (PVar "first") (PVar "count") PWild PWild)) (EBinOp "&&" (EBinOp ">=" (EVar "line") (EVar "first")) (EBinOp "<" (EVar "line") (EBinOp "+" (EVar "first") (EVar "count")))))) (EVar "regions"))))
(DTypeSig true "declRegions" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Region")))))))
(DFunDef false "declRegions" ((PVar "kind") (PVar "lineOf")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "start") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PVar "count") (EApp (EVar "linesIn") (EListLit (EVar "d")))) (DoLet false false (PVar "more") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "start") (EVar "count"))) (EVar "rest"))) (DoExpr (EMatch (EApp (EVar "lineOf") (EVar "d")) (arm (PCon "Some" (PVar "line")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "Region") (EVar "start")) (EVar "count")) (EVar "line")) (EVar "kind")) (EVar "more"))) (arm (PCon "None") () (EVar "more")))))))) (EVar "go")))
(DTypeSig true "withTarget" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "withTarget" ((PVar "header") (PVar "src")) (EBinOp "++" (EVar "header") (EListLit (ELit (LString "")) (EApp (EVar "renameUserMain") (EVar "src")) (ELit (LString "")))))
(DTypeSig true "spliceAfter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Splice"))))
(DFunDef false "spliceAfter" ((PVar "header") (PVar "src")) (EApp (EApp (EApp (EVar "Splice") (EBinOp "+" (EApp (EVar "listLen") (EVar "header")) (ELit (LInt 2)))) (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "src")))) (EListLit)))
(DTypeSig true "spliceLine" (TyFun (TyCon "Splice") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "spliceLine" ((PCon "Splice" (PVar "first") (PVar "count") PWild) (PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (EVar "first")) (EBinOp "<" (EVar "line") (EBinOp "+" (EVar "first") (EVar "count")))) (EApp (EVar "Some") (EBinOp "+" (EBinOp "-" (EVar "line") (EVar "first")) (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "blankShebang" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blankShebang" ((PVar "src")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "#!"))) (EVar "src")) (EMatch (EApp (EVar "splitNl") (EVar "src")) (arm (PCons PWild (PVar "rest")) () (EApp (EVar "joinNl") (EBinOp "::" (ELit (LString "")) (EVar "rest")))) (arm (PList) () (EVar "src"))) (EIf (EVar "otherwise") (EVar "src") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "MainHead" () ((variant "DefHead" (ConPos (TyCon "Int"))) (variant "SigHead" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DData Private "HeadEdit" () ((variant "RenameMain" (ConPos (TyCon "Int") (TyCon "String"))) (variant "UnitArg" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "editLine" (TyFun (TyCon "HeadEdit") (TyCon "Int")))
(DFunDef false "editLine" ((PCon "RenameMain" (PVar "line") PWild)) (EVar "line"))
(DFunDef false "editLine" ((PCon "UnitArg" (PVar "line") PWild)) (EVar "line"))
(DTypeSig false "headEdits" (TyFun (TyCon "MainHead") (TyApp (TyCon "List") (TyCon "HeadEdit"))))
(DFunDef false "headEdits" ((PCon "DefHead" (PVar "line"))) (EListLit (EApp (EApp (EVar "RenameMain") (EVar "line")) (ELit (LString " ()")))))
(DFunDef false "headEdits" ((PCon "SigHead" (PVar "line") (PVar "colonLine") (PVar "col"))) (EListLit (EApp (EApp (EVar "UnitArg") (EVar "colonLine")) (EVar "col")) (EApp (EApp (EVar "RenameMain") (EVar "line")) (ELit (LString "")))))
(DTypeSig false "mainHeads" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "MainHead"))))))
(DFunDef false "mainHeads" ((PVar "starts") (PCons (PCon "TIdent" (PLit (LString "main"))) (PVar "toks")) (PCons (PTuple (PVar "off") PWild) (PVar "spans"))) (EMatch (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "off")) (arm (PTuple (PVar "line") (PLit (LInt 0))) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "classifyHead") (EVar "starts")) (EVar "line")) (EVar "toks")) (EVar "spans")) (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")))) (arm PWild () (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")))))
(DFunDef false "mainHeads" ((PVar "starts") (PCons PWild (PVar "toks")) (PCons PWild (PVar "spans"))) (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")))
(DFunDef false "mainHeads" (PWild PWild PWild) (EListLit))
(DTypeSig false "classifyHead" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "MainHead"))))))
(DFunDef false "classifyHead" ((PVar "starts") (PVar "line") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "TColon") PWild) (PCons (PTuple (PVar "off") PWild) PWild)) (EMatch (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "off")) (arm (PTuple (PVar "colonLine") (PVar "col")) () (EApp (EApp (EApp (EVar "SigHead") (EVar "line")) (EVar "colonLine")) (EVar "col"))))) (clause ((PCons (PVar "tok") (PVar "toks")) (PCons PWild (PVar "spans"))) (EIf (EApp (EVar "isLayout") (EVar "tok")) (EApp (EApp (EVar "go") (EVar "toks")) (EVar "spans")) (EIf (EVar "otherwise") (EApp (EVar "DefHead") (EVar "line")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause (PWild PWild) (EApp (EVar "DefHead") (EVar "line"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "isLayout" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLayout" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "isLayout" ((PCon "TIndent")) (EVar "True"))
(DFunDef false "isLayout" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "isLayout" (PWild) (EVar "False"))
(DTypeSig false "applyEdits" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "HeadEdit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "applyEdits" ((PVar "name") (PVar "first") (PVar "edits0") (PVar "lines0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "lines")) (EVar "lines")) (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "n") (PVar "edits") (PCons (PVar "l") (PVar "ls"))) (EBlock (DoLet false false (PVar "edited") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "e")) (EIf (EBinOp "==" (EApp (EVar "editLine") (EVar "e")) (EVar "n")) (EApp (EApp (EApp (EVar "applyEdit") (EVar "name")) (EVar "e")) (EVar "acc")) (EVar "acc")))) (EVar "l")) (EVar "edits"))) (DoExpr (EBinOp "::" (EVar "edited") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp ">" (EApp (EVar "editLine") (EVar "e")) (EVar "n")))) (EVar "edits"))) (EVar "ls")))))))) (EApp (EApp (EApp (EVar "go") (EVar "first")) (EVar "edits0")) (EVar "lines0"))))
(DTypeSig false "applyEdit" (TyFun (TyCon "String") (TyFun (TyCon "HeadEdit") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "applyEdit" ((PVar "name") (PCon "RenameMain" PWild (PVar "suffix")) (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (ELit (LString "main")))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")))) (ELit (LString ""))))
(DFunDef false "applyEdit" (PWild (PCon "UnitArg" PWild (PVar "col")) (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "l")))) (ELit (LString " Unit ->"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false) (mem "lineStartsOf" false) (mem "offsetToLineColFast" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false) (mem "reverseL" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "indexOf" false) (mem "replaceAll" false) (mem "stripPrefix" false) (mem "trimAscii" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "take" false))))
(DData Public "Section" () ((variant "Section" (ConNamed (field "secPrefix" (TyCon "String")) (field "secImports" (TyApp (TyCon "List") (TyCon "String"))) (field "secDecls" (TyApp (TyCon "List") (TyCon "String"))) (field "secEntry" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "testSeedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "testSeedRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "runningMedaka" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "runningMedaka" ((PVar "root")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))))
(DData Public "PolicySource" () ((variant "PolicySource" (ConNamed (field "psFile" (TyCon "String")) (field "psText" (TyCon "String"))))) ())
(DTypeSig true "testPolicyRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "PolicySource"))))
(DFunDef false "testPolicyRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "testChildWords" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testChildWords" (PWild) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" (PVar "policy")) () (EListLit (ELit (LString "test")) (ELit (LString "--held")) (EFieldAccess (EVar "policy") "psFile") (EFieldAccess (EVar "policy") "psText"))) (arm (PCon "None") () (EListLit (ELit (LString "test"))))))
(DTypeSig true "probeBuildWords" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "probeBuildWords" (PWild) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" (PVar "policy")) () (EListLit (ELit (LString "build-held")) (EFieldAccess (EVar "policy") "psFile") (EFieldAccess (EVar "policy") "psText"))) (arm (PCon "None") () (EListLit (ELit (LString "build"))))))
(DTypeSig true "seedAssignments" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "seedAssignments" (PWild) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SEED=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "testRecordEnv" (TyCon "String"))
(DFunDef false "testRecordEnv" () (ELit (LString "MEDAKA_TEST_RECORD")))
(DTypeSig false "recordWithheld" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "recordWithheld" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "testRecordEnv")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "testRecordEnv"))) (ELit (LString "=")))))))
(DTypeSig true "emptyInputRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "emptyInputRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "builtLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "builtLine" ((PVar "token")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm-probe-built ")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString ""))))
(DTypeSig true "builtToken" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "builtToken" ((PVar "line")) (EApp (EApp (EVar "sentTagOf") (ELit (LString "vm-probe-built "))) (EVar "line")))
(DTypeSig true "seededWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "seededWords" ((PVar "assignmentsAndCommand")) (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EApp (EVar "recordWithheld") (ELit LUnit))) (EVar "assignmentsAndCommand")))
(DTypeSig true "runUnderSeed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))
(DFunDef false "runUnderSeed" ((PVar "assignmentsAndCommand")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "seededWords") (EVar "assignmentsAndCommand"))) (DoLet false false (PTuple (PVar "program") (PVar "arguments")) (EIf (EUnOp "!" (EVar "emptyInputRef")) (EApp (EApp (EVar "boundCommand") (ELit (LString "sh"))) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "exec env \"$@\" < /dev/null")) (ELit (LString "sh"))) (EVar "words"))) (EApp (EApp (EVar "boundCommand") (ELit (LString "env"))) (EVar "words")))) (DoExpr (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "arguments")))))
(DTypeSig true "boundCommand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "boundCommand" ((PVar "program") (PVar "arguments")) (ETuple (ELit (LString "sh")) (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "boundScript") (ELit (LString "sh")) (EVar "program")) (EVar "arguments"))))
(DTypeSig false "boundScript" (TyCon "String"))
(DFunDef false "boundScript" () (ELit (LString "if setpriv --pdeathsig KILL true 2>/dev/null; then\n  exec setpriv --pdeathsig KILL \"$@\"\nfi\nexec \"$@\"\n")))
(DTypeSig true "testTimeoutRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "testTimeoutRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "timedOutLine" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "timedOutLine" ((PVar "seconds")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "timedOutLead"))) (ELit (LString "still running after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seconds")))) (ELit (LString " s (--timeout "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seconds")))) (ELit (LString ")"))))
(DTypeSig false "timedOutLead" (TyCon "String"))
(DFunDef false "timedOutLead" () (ELit (LString "medaka test: timed out: ")))
(DTypeSig true "timedOutText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "timedOutText" ((PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "timed out: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "stripPrefix") (EVar "timedOutLead")) (EVar "line"))))
(DTypeSig false "sentTagOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sentTagOf" ((PVar "prefix") (PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "line")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sentinelLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "sentinelLine" ((PVar "prefix") (PVar "tag")) (EBinOp "++" (EVar "prefix") (EVar "tag")))
(DTypeSig true "noncedPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "noncedPrefix" ((PVar "base") (PVar "nonce")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "nonce"))) (ELit (LString "@@ "))))
(DTypeSig true "probeNameNonce" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "probeNameNonce" ((PVar "nonce")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "-"))) (ELit (LString "_"))) (EVar "nonce")))
(DTypeSig true "runtimeAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimeAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpRuntime_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "coreAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "coreAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpCore_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "envAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "envAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpEnv_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "startTag" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "startTag" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ".start"))))
(DTypeSig true "runtimeDependencyPrefix" (TyCon "String"))
(DFunDef false "runtimeDependencyPrefix" () (ELit (LString "np_runtime_dep_")))
(DTypeSig true "runtimeDependencyName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimeDependencyName" ((PVar "nonce")) (EBinOp "++" (EVar "runtimeDependencyPrefix") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "-"))) (ELit (LString "_"))) (EVar "nonce"))))
(DTypeSig true "runtimeShimModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimeShimModule" ((PVar "nonce")) (EBinOp "++" (EApp (EVar "runtimeDependencyName") (EVar "nonce")) (ELit (LString ".rt"))))
(DTypeSig true "envShimModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "envShimModule" ((PVar "nonce")) (EBinOp "++" (EApp (EVar "runtimeDependencyName") (EVar "nonce")) (ELit (LString ".sys"))))
(DTypeSig true "mintNonce" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "mintNonce" (PWild) (EApp (EApp (EVar "nonceBytes") (EApp (EVar "osEntropyBytes") (ELit (LInt 16)))) (ELit (LInt 0))))
(DTypeSig false "tokensRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "tokensRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "probeTokens" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "probeTokens" ((PVar "src")) (EMatch (EUnOp "!" (EVar "tokensRef")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "toks"))) ((GBool (EBinOp "==" (EVar "key") (EVar "src")))) (EVar "toks")) (arm PWild () (EBlock (DoLet false false (PVar "toks") (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokensRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "toks"))))) (DoExpr (EVar "toks"))))))
(DTypeSig false "nonceBytes" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "nonceBytes" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "bytes"))) (ELit (LString "")) (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "$core.index") (EVar "bytes")) (EVar "i"))) (DoLet false false (PVar "padding") (EIf (EBinOp "<" (EVar "byte") (ELit (LInt 10))) (ELit (LString "00")) (EIf (EBinOp "<" (EVar "byte") (ELit (LInt 100))) (ELit (LString "0")) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "padding") (EApp (EVar "intToString") (EVar "byte"))) (EApp (EApp (EVar "nonceBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig true "freshProbeNonce" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "freshProbeNonce" ((PVar "nonce") (PVar "prefixes") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "tokens") PWild) (EApp (EVar "probeTokens") (EVar "source"))) (DoLet false false (PVar "occupied") (EApp (EApp (EApp (EApp (EVar "occupiedNonceTokens") (EVar "nonce")) (EVar "prefixes")) (EVar "tokens")) (EVar "omEmpty"))) (DoLet false false (PVar "index") (EApp (EApp (EVar "freeNonceIndex") (EVar "occupied")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EMethodRef "index") (ELit (LInt 0))) (EVar "nonce") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "nonce"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString "")))))))
(DTypeSig false "occupiedNonceTokens" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "occupiedNonceTokens" ((PVar "nonce") (PVar "prefixes") (PVar "xs0") (PVar "occupied0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "occupied")) (EVar "occupied")) (clause ((PCons (PCon "TIdent" (PVar "name")) (PVar "rest")) (PVar "occupied")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "occupiedNonceName") (EVar "nonce")) (EVar "prefixes")) (EVar "name")) (EVar "occupied")))) (clause ((PCons (PCon "TUpper" (PVar "name")) (PVar "rest")) (PVar "occupied")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "occupiedNonceName") (EVar "nonce")) (EVar "prefixes")) (EVar "name")) (EVar "occupied")))) (clause ((PCons PWild (PVar "rest")) (PVar "occupied")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "occupied"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "occupied0"))))
(DTypeSig false "occupiedNonceName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "occupiedNonceName" ((PVar "nonce") (PVar "xs0") (PVar "name") (PVar "occupied0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "occupied")) (EVar "occupied")) (clause ((PCons (PVar "prefix") (PVar "rest")) (PVar "occupied")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EVar "prefix") (EVar "nonce"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "name")) (EBlock (DoLet false false (PVar "tail") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "stem"))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "tail") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "_"))) (EVar "tail"))) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "0"))) (ELit LUnit)) (EVar "occupied"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "tail"))) (DoLet false false (PVar "end") (EApp (EApp (EVar "nonceSuffixEnd") (EVar "chars")) (ELit (LInt 1)))) (DoLet false false (PVar "digits") (EIf (EBinOp ">" (EVar "end") (ELit (LInt 20))) (ELit (LString "")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EVar "end")) (EVar "tail")))) (DoLet false false (PVar "next") (EMatch (EApp (EVar "Int.parse") (EVar "digits")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EMethodRef "index"))) (ELit LUnit)) (EVar "used"))) (arm (PCon "None") () (EVar "used")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "next")))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "occupied"))))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "occupied")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "occupied0"))))
(DTypeSig false "nonceSuffixEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nonceSuffixEnd" ((PVar "chars") (PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EBinOp ">" (EVar "i") (ELit (LInt 20)))) (EVar "i") (EBlock (DoLet false false (PVar "char") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "char") (ELit (LChar "0"))) (EBinOp "<=" (EVar "char") (ELit (LChar "9")))) (EApp (EApp (EVar "nonceSuffixEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))))
(DTypeSig false "freeNonceIndex" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "freeNonceIndex" ((PVar "occupied") (PVar "index")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EMethodRef "index"))) (EVar "occupied")) (EApp (EApp (EVar "freeNonceIndex") (EVar "occupied")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EMethodRef "index")))
(DTypeSig true "endTag" (TyCon "String"))
(DFunDef false "endTag" () (ELit (LString "END")))
(DData Public "Chunk" () ((variant "Chunk" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))) ())
(DTypeSig true "chunksOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Chunk")))))
(DFunDef false "chunksOf" ((PVar "prefix") (PVar "lines")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EListLit)) (EVar "None")) (EListLit)) (EVar "lines"))))
(DTypeSig false "chunkScan" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Chunk"))))))))
(DFunDef false "chunkScan" (PWild (PVar "acc") (PVar "cur") (PVar "curLines") (PList)) (EApp (EApp (EApp (EApp (EVar "closeChunk") (EVar "acc")) (EVar "cur")) (EVar "curLines")) (EVar "False")))
(DFunDef false "chunkScan" ((PVar "prefix") (PVar "acc") (PVar "cur") (PVar "curLines") (PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EApp (EVar "sentTagOf") (EVar "prefix")) (EVar "l")) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EApp (EApp (EApp (EApp (EVar "closeChunk") (EVar "acc")) (EVar "cur")) (EVar "curLines")) (EVar "True"))) (EApp (EVar "Some") (EVar "t"))) (EListLit)) (EVar "rest"))) (arm (PCon "None") () (EMatch (EVar "cur") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EVar "acc")) (EVar "cur")) (EVar "curLines")) (EVar "rest"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "chunkScan") (EVar "prefix")) (EVar "acc")) (EVar "cur")) (EBinOp "::" (EVar "l") (EVar "curLines"))) (EVar "rest")))))))
(DTypeSig false "closeChunk" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Chunk")))))))
(DFunDef false "closeChunk" ((PVar "acc") (PCon "None") PWild PWild) (EVar "acc"))
(DFunDef false "closeChunk" ((PVar "acc") (PCon "Some" (PVar "t")) (PVar "curLines") (PVar "terminated")) (EBinOp "::" (EApp (EApp (EApp (EVar "Chunk") (EVar "t")) (EApp (EVar "reverseL") (EVar "curLines"))) (EVar "terminated")) (EVar "acc")))
(DTypeSig true "tagsInOrder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyCon "Bool"))))
(DFunDef false "tagsInOrder" (PWild (PList)) (EVar "True"))
(DFunDef false "tagsInOrder" ((PList) (PCons PWild PWild)) (EVar "False"))
(DFunDef false "tagsInOrder" ((PCons (PVar "e") (PVar "es")) (PCons (PCon "Chunk" (PVar "t") PWild PWild) (PVar "cs"))) (EBinOp "&&" (EBinOp "==" (EVar "e") (EVar "t")) (EApp (EApp (EVar "tagsInOrder") (EVar "es")) (EVar "cs"))))
(DTypeSig true "valuePrintExprWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "valuePrintExprWith" ((PVar "printer") (PVar "encoder") (PVar "expr")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "printer"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "encoder"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "expr"))) (ELit (LString "))"))))
(DTypeSig true "decodeValue" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "decodeValue" ((PList)) (EApp (EVar "Some") (ELit (LString ""))))
(DFunDef false "decodeValue" ((PCons (PVar "l") (PList))) (EApp (EVar "unquoteLit") (EVar "l")))
(DFunDef false "decodeValue" (PWild) (EVar "None"))
(DTypeSig false "unquoteLit" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unquoteLit" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "\"")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "\"")))) (EApp (EApp (EApp (EApp (EVar "unquoteScan") (EVar "cs")) (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit)) (EVar "None")))))
(DTypeSig false "unquoteScan" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "unquoteScan" ((PVar "cs") (PVar "i0") (PVar "end") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EApp (EVar "Some") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverseL") (EVar "acc"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "end")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "u"))) (EMatch (EApp (EApp (EApp (EVar "unicodeEscape") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "end")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "next"))) () (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "::" (EVar "c") (EVar "acc")))) (arm (PCon "None") () (EVar "None"))) (EMatch (EApp (EVar "unescapeChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs"))) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EVar "c") (EVar "acc")))) (arm (PCon "None") () (EVar "None"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "unicodeEscape" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "unicodeEscape" ((PVar "cs") (PVar "open") (PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "}"))))) (ERangeList (EVar "open") (EApp (EApp (EMethodRef "min") (EBinOp "-" (EVar "end") (ELit (LInt 1)))) (EBinOp "+" (EVar "open") (ELit (LInt 7)))) true))) (ELam ((PVar "close")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "{"))) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EMethodRef "slice") (EVar "cs")) (EVar "open")) (EVar "close"))))) (ELam ((PVar "digits")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (EVar "digits"))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "charFromCode") (EVar "code"))) (ELam ((PVar "c")) (EApp (EVar "Some") (ETuple (EVar "c") (EBinOp "+" (EVar "close") (ELit (LInt 1))))))))))))))
(DTypeSig false "unescapeChar" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "unescapeChar" ((PLit (LChar "n"))) (EApp (EVar "Some") (ELit (LChar "\n"))))
(DFunDef false "unescapeChar" ((PLit (LChar "t"))) (EApp (EVar "Some") (ELit (LChar "\t"))))
(DFunDef false "unescapeChar" ((PLit (LChar "r"))) (EApp (EVar "Some") (ELit (LChar "\r"))))
(DFunDef false "unescapeChar" ((PLit (LChar "0"))) (EApp (EVar "Some") (ELit (LChar "\0"))))
(DFunDef false "unescapeChar" ((PLit (LChar "\\"))) (EApp (EVar "Some") (ELit (LChar "\\"))))
(DFunDef false "unescapeChar" ((PLit (LChar "\""))) (EApp (EVar "Some") (ELit (LChar "\""))))
(DFunDef false "unescapeChar" (PWild) (EVar "None"))
(DTypeSig true "lookupChunk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "Option") (TyCon "Chunk")))))
(DFunDef false "lookupChunk" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupChunk" ((PVar "tag") (PCons (PCon "Chunk" (PVar "t") (PVar "ls") (PVar "done")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "t") (EVar "tag")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Chunk") (EVar "t")) (EVar "ls")) (EVar "done"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupChunk") (EVar "tag")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeAlias true "ProbeRun" () (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))
(DTypeSig false "resumeArguments" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "resumeArguments" ((PVar "i")) (EListLit (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "entryArms" (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "entryArms" ((PVar "runner") (PVar "first") (PVar "count")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    [\"")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "\"] => "))) (EApp (EVar "$core.display") (EApp (EVar "runner") (EVar "i")))) (ELit (LString " ()"))))) (ERangeList (EBinOp "+" (EVar "first") (ELit (LInt 1))) (EBinOp "+" (EVar "first") (EDictApp "count")) false)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    _ => ")) (EApp (EVar "$core.display") (EApp (EVar "runner") (EVar "first")))) (ELit (LString " ()"))))))
(DTypeSig true "resumeAfter" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyTuple (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "Option") (TyCon "Int"))))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyFun (TyCon "ProbeRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "List") (TyVar "b"))))))))))
(DFunDef false "resumeAfter" ((PVar "read") (PVar "first0") (PVar "items0") (PVar "ran0") (PVar "rerun")) (ELetGroup ((lgb "go" (clause ((PVar "first") (PVar "items") (PVar "ran")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "read") (EVar "first")) (EVar "items")) (EVar "ran"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "results") (PVar "ended")) () (EMatch (EVar "ended") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp "<" (EBinOp "+" (EBinOp "-" (EVar "j") (EVar "first")) (ELit (LInt 1))) (EApp (EVar "listLen") (EVar "items"))))) (EBlock (DoLet false false (PVar "done") (EBinOp "+" (EBinOp "-" (EVar "j") (EVar "first")) (ELit (LInt 1)))) (DoLet false false (PVar "notRun") (EApp (EApp (EVar "drop") (EVar "done")) (EVar "results"))) (DoLet false false (PVar "rest") (EMatch (EApp (EVar "rerun") (EApp (EVar "resumeArguments") (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EVar "notRun")) (arm (PCon "Ok" (PVar "again")) () (EApp (EApp (EVar "resultOr") (EVar "notRun")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EApp (EApp (EVar "drop") (EVar "done")) (EVar "items"))) (EVar "again")))))) (DoExpr (EApp (EVar "Ok") (EBinOp "++" (EApp (EApp (EVar "take") (EVar "done")) (EVar "results")) (EVar "rest")))))) (arm PWild () (EApp (EVar "Ok") (EVar "results"))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "first0")) (EVar "items0")) (EVar "ran0"))))
(DTypeSig false "firstNonEmptyLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstNonEmptyLine" ((PList)) (ELit (LString "")))
(DFunDef false "firstNonEmptyLine" ((PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "l")) (ELit (LString ""))) (EApp (EVar "firstNonEmptyLine") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EVar "trimAscii") (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "abortLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "abortLine" ((PVar "stderrLines")) (EMatch (EApp (EVar "last") (EVar "stderrLines")) (arm (PCon "Some" (PVar "line")) ((GBool (EApp (EApp (EVar "startsWith") (EVar "timedOutLead")) (EVar "line")))) (EVar "line")) (arm PWild () (EMatch (EApp (EVar "last") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "line")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "runtime error [E-"))) (EVar "line"))))) (EVar "stderrLines"))) (arm (PCon "Some" (PVar "line")) () (EApp (EVar "trimAscii") (EVar "line"))) (arm (PCon "None") () (EApp (EVar "firstNonEmptyLine") (EVar "stderrLines")))))))
(DTypeSig false "userMainName" (TyCon "String"))
(DFunDef false "userMainName" () (ELit (LString "__probe_user_main__")))
(DTypeSig false "freshMainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "freshMainName" ((PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "userMainName"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "src")) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "name"))))))) (EIf (EApp (EApp (EVar "contains") (EVar "userMainName")) (EVar "src")) (EApp (EVar "go") (ELit (LInt 2))) (EIf (EVar "otherwise") (EVar "userMainName") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "renameUserMain" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "renameUserMain" ((PVar "src")) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStartsOf") (EVar "src"))) (DoLet false false (PTuple (PVar "toks") (PVar "spans")) (EApp (EVar "probeTokens") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")) (arm (PList) () (EApp (EVar "blankShebang") (EVar "src"))) (arm (PVar "heads") () (EApp (EVar "blankShebang") (EApp (EVar "joinNl") (EApp (EApp (EApp (EApp (EVar "applyEdits") (EApp (EVar "freshMainName") (EVar "src"))) (ELit (LInt 1))) (EApp (EApp (EDictApp "flatMap") (EVar "headEdits")) (EVar "heads"))) (EApp (EVar "splitNl") (EVar "src"))))))))))
(DData Public "Splice" () ((variant "Splice" (ConPos (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Region"))))) ())
(DImpl true "Eq" ((TyCon "Splice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Splice" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Splice" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Splice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Splice" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Splice ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "Region" () ((variant "Region" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Region")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Region" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "Region" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "Region")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Region" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Region ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "noSplice" (TyCon "Splice"))
(DFunDef false "noSplice" () (EApp (EApp (EApp (EVar "Splice") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DTypeSig true "withRegions" (TyFun (TyCon "Splice") (TyFun (TyApp (TyCon "List") (TyCon "Region")) (TyCon "Splice"))))
(DFunDef false "withRegions" ((PCon "Splice" (PVar "first") (PVar "count") (PVar "regions")) (PVar "more")) (EApp (EApp (EApp (EVar "Splice") (EVar "first")) (EDictApp "count")) (EBinOp "++" (EVar "regions") (EVar "more"))))
(DTypeSig true "declsStart" (TyFun (TyCon "Splice") (TyCon "Int")))
(DFunDef false "declsStart" ((PCon "Splice" (PVar "first") (PVar "count") PWild)) (EBinOp "+" (EBinOp "+" (EVar "first") (EDictApp "count")) (ELit (LInt 1))))
(DTypeSig true "linesIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "linesIn" ((PVar "decls")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "d"))))) (EVar "decls"))))
(DTypeSig true "regionLine" (TyFun (TyCon "Splice") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "regionLine" ((PCon "Splice" PWild PWild (PVar "regions")) (PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Region" PWild PWild (PVar "source") (PVar "kind"))) (ETuple (EVar "source") (EVar "kind")))) (EApp (EApp (EDictApp "find") (ELam ((PCon "Region" (PVar "first") (PVar "count") PWild PWild)) (EBinOp "&&" (EBinOp ">=" (EVar "line") (EVar "first")) (EBinOp "<" (EVar "line") (EBinOp "+" (EVar "first") (EDictApp "count")))))) (EVar "regions"))))
(DTypeSig true "declRegions" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Region")))))))
(DFunDef false "declRegions" ((PVar "kind") (PVar "lineOf")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "start") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PVar "count") (EApp (EVar "linesIn") (EListLit (EVar "d")))) (DoLet false false (PVar "more") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "start") (EDictApp "count"))) (EVar "rest"))) (DoExpr (EMatch (EApp (EVar "lineOf") (EVar "d")) (arm (PCon "Some" (PVar "line")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "Region") (EVar "start")) (EDictApp "count")) (EVar "line")) (EVar "kind")) (EVar "more"))) (arm (PCon "None") () (EVar "more")))))))) (EVar "go")))
(DTypeSig true "withTarget" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "withTarget" ((PVar "header") (PVar "src")) (EBinOp "++" (EVar "header") (EListLit (ELit (LString "")) (EApp (EVar "renameUserMain") (EVar "src")) (ELit (LString "")))))
(DTypeSig true "spliceAfter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Splice"))))
(DFunDef false "spliceAfter" ((PVar "header") (PVar "src")) (EApp (EApp (EApp (EVar "Splice") (EBinOp "+" (EApp (EVar "listLen") (EVar "header")) (ELit (LInt 2)))) (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "src")))) (EListLit)))
(DTypeSig true "spliceLine" (TyFun (TyCon "Splice") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "spliceLine" ((PCon "Splice" (PVar "first") (PVar "count") PWild) (PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (EVar "first")) (EBinOp "<" (EVar "line") (EBinOp "+" (EVar "first") (EDictApp "count")))) (EApp (EVar "Some") (EBinOp "+" (EBinOp "-" (EVar "line") (EVar "first")) (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "blankShebang" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blankShebang" ((PVar "src")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "#!"))) (EVar "src")) (EMatch (EApp (EVar "splitNl") (EVar "src")) (arm (PCons PWild (PVar "rest")) () (EApp (EVar "joinNl") (EBinOp "::" (ELit (LString "")) (EVar "rest")))) (arm (PList) () (EVar "src"))) (EIf (EVar "otherwise") (EVar "src") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "MainHead" () ((variant "DefHead" (ConPos (TyCon "Int"))) (variant "SigHead" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DData Private "HeadEdit" () ((variant "RenameMain" (ConPos (TyCon "Int") (TyCon "String"))) (variant "UnitArg" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "editLine" (TyFun (TyCon "HeadEdit") (TyCon "Int")))
(DFunDef false "editLine" ((PCon "RenameMain" (PVar "line") PWild)) (EVar "line"))
(DFunDef false "editLine" ((PCon "UnitArg" (PVar "line") PWild)) (EVar "line"))
(DTypeSig false "headEdits" (TyFun (TyCon "MainHead") (TyApp (TyCon "List") (TyCon "HeadEdit"))))
(DFunDef false "headEdits" ((PCon "DefHead" (PVar "line"))) (EListLit (EApp (EApp (EVar "RenameMain") (EVar "line")) (ELit (LString " ()")))))
(DFunDef false "headEdits" ((PCon "SigHead" (PVar "line") (PVar "colonLine") (PVar "col"))) (EListLit (EApp (EApp (EVar "UnitArg") (EVar "colonLine")) (EVar "col")) (EApp (EApp (EVar "RenameMain") (EVar "line")) (ELit (LString "")))))
(DTypeSig false "mainHeads" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "MainHead"))))))
(DFunDef false "mainHeads" ((PVar "starts") (PCons (PCon "TIdent" (PLit (LString "main"))) (PVar "toks")) (PCons (PTuple (PVar "off") PWild) (PVar "spans"))) (EMatch (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "off")) (arm (PTuple (PVar "line") (PLit (LInt 0))) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "classifyHead") (EVar "starts")) (EVar "line")) (EVar "toks")) (EVar "spans")) (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")))) (arm PWild () (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")))))
(DFunDef false "mainHeads" ((PVar "starts") (PCons PWild (PVar "toks")) (PCons PWild (PVar "spans"))) (EApp (EApp (EApp (EVar "mainHeads") (EVar "starts")) (EVar "toks")) (EVar "spans")))
(DFunDef false "mainHeads" (PWild PWild PWild) (EListLit))
(DTypeSig false "classifyHead" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "MainHead"))))))
(DFunDef false "classifyHead" ((PVar "starts") (PVar "line") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "TColon") PWild) (PCons (PTuple (PVar "off") PWild) PWild)) (EMatch (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "off")) (arm (PTuple (PVar "colonLine") (PVar "col")) () (EApp (EApp (EApp (EVar "SigHead") (EVar "line")) (EVar "colonLine")) (EVar "col"))))) (clause ((PCons (PVar "tok") (PVar "toks")) (PCons PWild (PVar "spans"))) (EIf (EApp (EVar "isLayout") (EVar "tok")) (EApp (EApp (EVar "go") (EVar "toks")) (EVar "spans")) (EIf (EVar "otherwise") (EApp (EVar "DefHead") (EVar "line")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause (PWild PWild) (EApp (EVar "DefHead") (EVar "line"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "isLayout" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLayout" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "isLayout" ((PCon "TIndent")) (EVar "True"))
(DFunDef false "isLayout" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "isLayout" (PWild) (EVar "False"))
(DTypeSig false "applyEdits" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "HeadEdit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "applyEdits" ((PVar "name") (PVar "first") (PVar "edits0") (PVar "lines0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "lines")) (EVar "lines")) (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "n") (PVar "edits") (PCons (PVar "l") (PVar "ls"))) (EBlock (DoLet false false (PVar "edited") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "e")) (EIf (EBinOp "==" (EApp (EVar "editLine") (EVar "e")) (EVar "n")) (EApp (EApp (EApp (EVar "applyEdit") (EVar "name")) (EVar "e")) (EVar "acc")) (EVar "acc")))) (EVar "l")) (EVar "edits"))) (DoExpr (EBinOp "::" (EVar "edited") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp ">" (EApp (EVar "editLine") (EVar "e")) (EVar "n")))) (EVar "edits"))) (EVar "ls")))))))) (EApp (EApp (EApp (EVar "go") (EVar "first")) (EVar "edits0")) (EVar "lines0"))))
(DTypeSig false "applyEdit" (TyFun (TyCon "String") (TyFun (TyCon "HeadEdit") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "applyEdit" ((PVar "name") (PCon "RenameMain" PWild (PVar "suffix")) (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (ELit (LString "main")))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")))) (ELit (LString ""))))
(DFunDef false "applyEdit" (PWild (PCon "UnitArg" PWild (PVar "col")) (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "l")))) (ELit (LString " Unit ->"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")))) (ELit (LString ""))))
