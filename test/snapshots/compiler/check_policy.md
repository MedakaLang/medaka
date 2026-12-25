# META
source_lines=1439
stages=DESUGAR,MARK
# SOURCE
import types.capability_manifest.{
  CapabilityManifest(..), ManifestRequest(..), ManifestLookup(..),
  InvocationProtocol(..), FrozenAtom(..), FrozenAuthority(..), FrozenVariable,
  lookupManifest
}
import types.capability_policy.{manifestAllowedBy, permitAmong, qualifiedLabel}
import map as FV
import map.{Map}
import types.target_profile.{isGatedLabel}
import types.effect_domain.{renderAxisVal}
import frontend.ast.{TyConOrigin(..), bareDecl}
import driver.loader.{moduleNameOf}
import string.{
  chars, contains as hasText, lines, stripPrefix, trimAscii, trimLeft
}
import tools.run_policy.{
  AxisGrants, Grant(..), RunPolicy(..), decidingEntries, grantEntries,
  policyKey, qualifiedKeys, readGrantLines, readPolicy
}
import support.manifest.{tomlQuoted}
import types.effect_domain.{
  canonParam, drender, isSubTop, Param(..), pathClimbs, pathSpelling,
  programSpelling
}
import types.effect_authority.{authConsts}
import types.effect_param_decode.{atomOfLabel, dtopIn}
import backend.core_validate.{externLabels}
import types.effect_policy as EP
import types.effect_policy.{
  PolicyVerdict(..), Permit(..), buildCallGraph, fnEffectsTable, refusedLike,
  topNames, viaChain, allOk
}
import types.effect_rows.{
  atomKey, atomLabel, atomAuth, labelKey, Atom(..), EffLabel(..)
}
import ir.dce.{
  ReachRoots(..), declaresBuiltins, reachedExternRoutes, runtimeUnit
}
-- compiler/tools/check_policy.mdk — the native `medaka check-policy` capability
-- policy checker.  Given a
-- plugin file, a policy (`--allow L1,L2,…`) and an entry function (`--fn name`):
--   1. the CLI loads the file and its imports as `medaka check` does and refuses
--      what `check` refuses; `analyzeProgram` elaborates the loaded program once,
--      and `manifest` reads its row from the same analysis;
--   2. build a call graph (name → set of called top-level names) from the
--      DESUGARED ASTs of the program's own modules (conservative EVar collection);
--   3. the inferred schemes include prelude names -- `--fn <name>` is arbitrary
--      user input looked up DIRECTLY in the effect table (see `analyzeProgram`);
--   4. read each fn's inferred effect row → its concrete labels
--      (effrowLabels/atomLabel);
--   5. policy compare: a label is forbidden iff it is NOT in the policy set
--      or its parameter is outside every entry the policy gives that label
--      (`--allow 'Net=host/*'`);
--   6. if any forbidden label → REJECT with the call chain that introduces the
--      forbidden effects (`effectRoute`); else ACCEPT and run the plugin on a sample
--      request with stub platform capabilities (cacheGet/cacheSet/logEvent).
--
-- The evaluator's externBindings is fixed and user-declared `extern`s get no eval
-- cell, so the platform stubs are SYNTHESIZED Medaka funDefs (parsed from a tiny source
-- string) that shadow those names, prepended to the prelude and driven by
-- evalModulesRootEnvFacts + apply.  The stubbed `logEvent` writes the `   [LOG] …`
-- line directly to the captured output buffer (eval's outputChunks), so the log
-- comes before the result.

import frontend.ast.{
  EffParamTy(..), effParamSurface, Decl(..), Expr(..), noBinderId, noDeclLoc
}
import driver.main_autoprint.{shouldAutoPrintMain}
import frontend.parser.{parse}
import frontend.desugar.{desugar}
import types.repr.{Scheme(..), Mono(..), normalize}
import types.private_mangle.{
  ScopedUnit(..), mangleCtorCollisionsPair, scopeUnitNames
}
import types.publish.{TcReport, moduleSchemes}
import types.tc_types.{
  ElabResult, DriveInputs(..), DriveOutputs(..), StepKeys, DeclEnvModule(..)
}
import frontend.resolve.{
  ResolvedProgram, resolvedRuntime, resolvedCore, resolvedModules
}
import types.typecheck.{
  elaborateModulesWithReport,
  elaborateModulesKeyed,
  entrySplit,
  pubSchemes,
  bindingGrantArity,
}
import types.program_facts.{factsOfElab}
import types.runtime_abi.{runtimeAbi}
import eval.eval.{
  Value(..), evalModulesRootEnvFacts, buildStampExterns, externBindings, apply,
  readOutput, resetOutput, ppValue
}
import support.util.{
  sortUniqS, joinWith, escStr, lookupAssoc, filterList, listLen, anyList,
  contains, dedup, isNonEmptyL, zipL
}
import list.{drop, last, mapWithIndex, partition, replicate, reverse, unique}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omKeys, omLookup
}

-- ── policy args ──────────────────────────────────────────────────────────
public export data PolicyArgs = PolicyArgs (Option String) String String

-- The entries of an `--allow` value: the text between its commas.  A comma in
-- double quotes, or inside the `{…}` or `[…]` of a value, separates nothing.
splitComma : String -> List String
splitComma s = go 0 0 []
  where
    cs = stringToChars s
    n = arrayLength cs
    go start i open
      | i >= n = [sliceStr cs start n]
      | arrayGetUnsafe i cs == '"' = go start (afterQuote cs n (i + 1)) open
      | arrayGetUnsafe i cs == '{' = go start (i + 1) ('{' :: open)
      | arrayGetUnsafe i cs == '[' && opensValue cs start i =
        go start (i + 1) ('[' :: open)
      | closes (arrayGetUnsafe i cs) open = go start (i + 1) (drop 1 open)
      | arrayGetUnsafe i cs == ',' && listIsEmpty open =
        sliceStr cs start i :: go (i + 1) (i + 1) []
      | otherwise = go start (i + 1) open

-- Whether [c] closes the bracket opened last.  Any other closing bracket is a
-- character of a bare pattern.
closes : Char -> List Char -> Bool
closes '}' ('{' :: _) = True
closes ']' ('[' :: _) = True
closes _ _ = False

-- Whether the `[` at [i] opens an entry's value: nothing but blanks lies
-- between it and the `=` before it.  Any other `[` is a character of a bare
-- pattern, and no comma after it is held back.
opensValue : Array Char -> Int -> Int -> Bool
opensValue cs start i0 = go (i0 - 1)
  where
    go i
      | i < start = False
      | isBlank (arrayGetUnsafe i cs) = go (i - 1)
      | otherwise = arrayGetUnsafe i cs == '='

isBlank : Char -> Bool
isBlank c = c == ' ' || c == '\t'

-- [s] without the spaces and tabs at its ends: the blanks the file's reader
-- skips around a key, `=` and a value, where `trim` and `trimAscii` take more.
unpadded : String -> String
unpadded s = sliceStr cs (from 0) (upTo n)
  where
    cs = stringToChars s
    n = arrayLength cs
    from i
      | i < n && isBlank (arrayGetUnsafe i cs) = from (i + 1)
      | otherwise = i
    upTo j
      | j > 0 && isBlank (arrayGetUnsafe (j - 1) cs) = upTo (j - 1)
      | otherwise = j

sliceStr : Array Char -> Int -> Int -> String
sliceStr cs a b = stringFromChars (arrayFromList (sliceGo cs a b))

sliceGo : Array Char -> Int -> Int -> List Char
sliceGo cs a0 b = go a0
  where
    go a
      | a >= b = []
      | otherwise = arrayGetUnsafe a cs :: go (a + 1)

-- ── policy as (label, written parameter) ───────────────────────────────────
-- The policy an `--allow` list states: the one `run --policy` would read from
-- a file that grants the same, so that the verdict is the run's
-- (`policyVerdict`).  Each entry is a bare label `L` (the label's whole
-- domain) or `L=value`, whose value is a pattern (`Net=a.com/*`), a set
-- (`Env={HOME,PATH}`) or a product's axes (`Net=Host=a.com/*;Method={GET}`,
-- `;` between axes).  It is rewritten to the line of a policy file it says
-- (`entryLine`) and read by the file's reader, which alone says what a key, a
-- string and a table mean; an entry that opens with a double quote or holds a
-- line break is that file's text already and is read as written.  A label
-- granted by several entries is granted what any of them grants, as a row's
-- atoms of one label are.
--
-- A text with a line that opens a table is no list of entries: it is a policy
-- file whole, read by the file's reader and by nothing here.  A comma in it
-- is the file's, so a line cut from its table can never become a grant of
-- its own.
--
-- Blanks are the reader's: it trims a line with `trimAscii`, and skips spaces
-- and tabs around a key, `=` and a value (`unpadded`).  Any other space is
-- a character of the key or the value it stands in.
parsePolicy : String -> Result String RunPolicy
parsePolicy s
  | any opensTable (lines s) = match readPolicy "" s
    Err why =>
      Err
        "the `--allow` text opens a table, so it is read whole as a policy file\{why}"
    Ok policy => Ok ({ policy | file = "--allow" })
  | otherwise = do
    entries <- allOk
      (map parsePolicyTok (filter (tok => trimAscii tok /= "") (splitComma s)))
    grants <- joinedGrants (flatMap identity entries)
    Ok RunPolicy { file = "--allow", grants = grants, declared = [] }

parsePolicyTok : String -> Result String (List (String, Grant))
parsePolicyTok spelled =
  let tok = trimAscii spelled
  let read =
    if hasText "\n" tok then
      grantLines tok
    else match (andThen
      (andThen (unmarked True tok) (_ => entryLine tok))
      grantLines)
      -- An entry of one line has no line to number.
      Err why => Err (optionOr why (stripPrefix "line 1: " why))
      grants => grants
  match read
    Err why => Err "policy entry '\{tok}': \{why}"
    grants => grants

-- The line of a policy file that the one-line entry [tok] says.  One that
-- opens with a double quote is a line of that file already, as a manifest
-- prints a key that names a module; a key alone, in either form, is its label
-- granted whole.
entryLine : String -> Result String String
entryLine tok =
  let cs = stringToChars tok
  let n = arrayLength cs
  match splitOnFirstEq cs n 0
    None if isQuoted tok => Ok "\{tok} = true"
    None => map (key => "\{key} = true") (keyText tok)
    Some _ if isQuoted tok => Ok tok
    Some i => do
      key <- keyText (unpadded (sliceStr cs 0 i))
      value <- valueText (unpadded (sliceStr cs (i + 1) n))
      Ok "\{key} = \{value}"

-- A bare key as a policy file writes it: a label or `module.label`, quoted so
-- that its `.` stays part of the key.
keyText : String -> Result String String
keyText key
  | key == "" = Err "no label stands before the `=`"
  | isNamed key = Ok (tomlQuoted key)
  | otherwise =
    Err
      "`\{key}` is no label; write `L`, `L=value` or `module.L=value`, or the whole entry as a manifest prints it, its key in double quotes"

labelChar : Char -> Bool
labelChar c = charIsAlpha c || c >= '0' && c <= '9' || c == '_' || c == '.'

-- Whether [text] is names joined by dots, as a label, a module key or an axis
-- is written bare.  A prime belongs to the name it follows (`Host'`): one
-- that opens the text or a segment is a quote, which a policy file reads as
-- the key inside it.
isNamed : String -> Bool
isNamed text = go False (chars text)
  where
    go _ [] = True
    go inName (c :: rest)
      | c == '\'' = inName && go True rest
      | otherwise = labelChar c && go (c /= '.') rest

-- The value of an entry as a policy file writes it.  One that opens with `"`,
-- `[` or a table's `{` is the file's already.  `{a,b}` is the array of its
-- members, `Axis=v;Axis={a,b}` a table of axes, and any other text is the
-- string holding it: `Exec=true` is the program of that name.
valueText : String -> Result String String
valueText rhs
  | stringStartsWith "\"" rhs || stringStartsWith "[" rhs = Ok rhs
  | isBraced rhs && rhsIsProduct rhs = Ok rhs
  | isBraced rhs = membersText rhs
  | rhsIsProduct rhs =
    map
      (axes => "{ \{joinWith ", " axes} }")
      (allOk
        (map axisText (filter (part => unpadded part /= "") (splitSemi rhs))))
  | otherwise = bareText rhs

-- Text with no quotes around it, as the string holding it.  A quote or a
-- brace in it is one of the forms above left open, which is no value.
bareText : String -> Result String String
bareText text
  | any (c => c == '"' || c == '{' || c == '}') (chars text) =
    Err
      "`\{text}` is no value: a quote or a brace in it is not closed; write the value in double quotes if it holds one"
  | otherwise = Ok (tomlQuoted text)

isBraced : String -> Bool
isBraced rhs = stringStartsWith "{" rhs && stringEndsWith "}" rhs

-- `{a, "b,c"}` as an array of strings: a member in quotes is a string already,
-- any other is the text between the commas.
membersText : String -> Result String String
membersText braced =
  let inner = stringSlice 1 (stringLength braced - 1) braced
  if unpadded inner == "" then
    Ok "[]"
  else
    map
      (members => "[\{joinWith ", " members}]")
      (allOk
        (map
          (written => memberText braced (unpadded written))
          (splitAt ',' inner)))

memberText : String -> String -> Result String String
memberText braced written
  | stringStartsWith "\"" written = Ok written
  | written == "" =
    Err "`\{braced}` has an empty member; write `\"\"` for the empty string"
  | otherwise = bareText written

-- One axis of `Axis=value;Axis={a,b}` as a key of an inline table.
axisText : String -> Result String String
axisText spec =
  let cs = stringToChars spec
  let n = arrayLength cs
  match splitOnFirstEq cs n 0
    None =>
      Err
        "axis '\{unpadded spec}' has no value; write `\{unpadded spec}=…`, or leave the axis out for its whole domain"
    Some i =>
      let axis = unpadded (sliceStr cs 0 i)
      let value = unpadded (sliceStr cs (i + 1) n)
      if axis == "" || not (isNamed axis) || hasText "." axis then
        Err "`\{axis}` is no axis name"
      else if value == "" then
        Err
          "axis '\{axis}' has no value; write `\{axis}=…`, or leave the axis out for its whole domain"
      else
        map (text => "\{tomlQuoted axis} = \{text}") (axisValueText value)

axisValueText : String -> Result String String
axisValueText value
  | stringStartsWith "\"" value || stringStartsWith "[" value = Ok value
  | isBraced value = membersText value
  | otherwise = bareText value

-- One grant for each key, in the order the keys first appear.
joinedGrants : List (String, Grant) -> Result String (List (String, Grant))
joinedGrants entries =
  let add (order, byKey) (key, grant) = match FV.get key byKey
    None => (key :: order, FV.insert key [grant] byKey)
    Some later => (order, FV.insert key (grant :: later) byKey)
  let (order, byKey) = fold add ([], FV.empty) entries
  let joined key =
    map
      (grant => (key, grant))
      (joinGrants key (reverse (optionOr [] (FV.get key byKey))))
  allOk (map joined (reverse order))

-- What the entries for one key grant together, whatever their order: the
-- whole label if any says so, else the union of their elements or of their
-- tables.  Elements beside tables are refused: which axis an element is on is
-- the label's to say, and a policy has no domain.
joinGrants : String -> List Grant -> Result String Grant
joinGrants _ [only] = Ok only
joinGrants key grants
  | any isWhole grants = Ok Whole
  | otherwise = match (traverse elementsOf grants, traverse tablesOf grants)
    (Some elements, _) => Ok (Elements (flatMap identity elements))
    (_, Some tables) =>
      Ok
        (Tables
          (FV.fromList
            (mapWithIndex
              (i axes => (intToString i, axes))
              (flatMap identity tables))))
    _ =>
      Err
        "`\{key}` is granted both values and tables of axes; write each value as a table of its axis, `\{key} = [{ Axis = \"value\" }, { … }]`"

isWhole : Grant -> Bool
isWhole Whole = True
isWhole _ = False

elementsOf : Grant -> Option (List String)
elementsOf (Elements elements) = Some elements
elementsOf _ = None

tablesOf : Grant -> Option (List AxisGrants)
tablesOf (Axes axes) = Some [axes]
tablesOf (Tables tables) = Some (FV.values tables)
tablesOf _ = None

isQuoted : String -> Bool
isQuoted key = stringStartsWith "\"" key

-- What lines of a policy file's `[agent.capabilities]` grant.  The split at
-- commas reads double quotes alone, and the file's reader also reads a `#`
-- comment and a single-quoted key, either of which would end or hold a quote
-- for one of the two and not for the other: `L = "a" # ", M` would grant `M`.
-- So both are refused outside double quotes.  A line that opens a table can
-- stand here only after a comma, which has cut it from the lines before it.
grantLines : String -> Result String (List (String, Grant))
grantLines text = do
  _ <- allOk (map readableLine (lines text))
  policy <- readGrantLines text
  Ok policy.grants

opensTable : String -> Bool
opensTable line = stringStartsWith "[" (trimAscii line)

readableLine : String -> Result String Unit
readableLine line
  | opensTable line =
    Err
      "`\{trimAscii line}` opens a table, which is read where the whole `--allow` text is a policy file: there a line begins with it, and here a comma stands before it"
  | otherwise = unmarked False line

-- [text] with no `#` and no `'` outside double quotes.  The text of a policy
-- file takes no prime ([primes] False): there a primed name is in double
-- quotes.  A one-line entry may name a label or an axis bare, prime included.
unmarked : Bool -> String -> Result String Unit
unmarked primes text = match markOutsideQuotes primes (stringToChars text)
  Some '#' =>
    Err
      "a `#` comment is not read in `--allow`; take it out, or put the `#` in double quotes if it is part of a key or a value"
  Some _ =>
    Err
      "a single-quoted key or string is not read in `--allow`; write it in double quotes"
  None => Ok ()

-- Split [s] at each [sep] outside quotes: a product rhs at `;`, the axis
-- separator, and a set's members at `,`.
splitAt : Char -> String -> List String
splitAt sep s = go 0 0
  where
    cs = stringToChars s
    n = arrayLength cs
    go start i
      | i >= n = [sliceStr cs start n]
      | arrayGetUnsafe i cs == '"' = go start (afterQuote cs n (i + 1))
      | arrayGetUnsafe i cs == sep = sliceStr cs start i :: go (i + 1) (i + 1)
      | otherwise = go start (i + 1)

splitSemi : String -> List String
splitSemi = splitAt ';'

-- a policy rhs is a product when it contains an axis assignment `=` (after the
-- label `=` already consumed) — e.g. `Host="…"` / `Method={…}`.  A bare prefix
-- pattern (`a.com/*`) has no `=`.
rhsIsProduct : String -> Bool
rhsIsProduct rhs =
  isSome
    (splitOnFirstEq (stringToChars rhs) (arrayLength (stringToChars rhs)) 0)

-- The index after the `"` that closes a quoted pattern opened before [i], or
-- [n] when none does.  A separator inside the quotes is part of the pattern:
-- `FileRead="in/a=b,c"` is one entry.  A backslash takes the character after
-- it, as in a TOML string, so `\"` closes nothing.
afterQuote : Array Char -> Int -> Int -> Int
afterQuote cs n i0 = go i0
  where
    go i
      | i >= n = n
      | arrayGetUnsafe i cs == '"' = i + 1
      | arrayGetUnsafe i cs == '\\' = go (i + 2)
      | otherwise = go (i + 1)

-- The first `#` or `'` outside double quotes.  With [primes], a `'` straight
-- after a name's character is that name's prime (`Host'`) and is passed over:
-- a single-quoted string opens after a blank, `=`, `.`, a bracket or nothing.
markOutsideQuotes : Bool -> Array Char -> Option Char
markOutsideQuotes primes cs = go 0
  where
    n = arrayLength cs
    primed i = primes && i > 0 && primeBase (arrayGetUnsafe (i - 1) cs)
    go i
      | i >= n = None
      | arrayGetUnsafe i cs == '"' = go (afterQuote cs n (i + 1))
      | arrayGetUnsafe i cs == '#' = Some '#'
      | arrayGetUnsafe i cs == '\'' && not (primed i) = Some '\''
      | otherwise = go (i + 1)

-- A character a prime may follow: one of a name, or another prime.
primeBase : Char -> Bool
primeBase c = c /= '.' && labelChar c || c == '\''

-- Index of the first '=' outside quotes in the char array, or None.
splitOnFirstEq : Array Char -> Int -> Int -> Option Int
splitOnFirstEq cs n i0 = go i0
  where
    go i
      | i >= n = None
      | arrayGetUnsafe i cs == '"' = go (afterQuote cs n (i + 1))
      | arrayGetUnsafe i cs == '=' = Some i
      | otherwise = go (i + 1)

-- [policy] as a reject report renders it (`{…}`): each key with what it was
-- written to grant, a table as one entry with its axes.  The domain [domainOf]
-- gives a key shapes the text only (a Set's members are shown together); a
-- verdict reads each label's own (`decidingEntries`).
export
grantLabels : (String -> Option Param) -> RunPolicy -> List String
grantLabels domainOf policy =
  flatMap
    ((key, grant) => grantTexts (optionOr PUnit (domainOf key)) key grant)
    policy.grants

grantTexts : Param -> String -> Grant -> List String
grantTexts domain key grant =
  let shown = shownKey key
  match grant
    Whole => [shown]
    Elements [] => ["\{shown} {}"]
    Elements elements =>
      policyLabels
        (map
          (entry => (shown, entry))
          (grantEntries domain (Elements elements)))
    Axes axes => [shown ++ tableText domain axes]
    Tables tables =>
      map (axes => shown ++ tableText domain axes) (FV.values tables)

-- A key as the report shows it: a label or `module.label` as it is, and any
-- other in quotes, so that a key holding a space or a comma is not read as
-- two grants.
shownKey : String -> String
shownKey key = if isNamed key then key else tomlQuoted key

-- A table as written: an axis granted whole is `Axis=*`, one value on an axis
-- that is no Set is the value, and several values are shown together.
tableText : Param -> AxisGrants -> String
tableText domain axes =
  let schema = match domain
    PProduct declared => declared
    _ => []
  let shown (axis, elements) = match (elements, lookupAssoc axis schema)
    (None, _) => (shownKey axis, EPTop)
    (Some [one], Some (PSet _)) => (shownKey axis, EPSet [one])
    (Some [one], _) => (shownKey axis, EPLit one)
    (Some several, _) => (shownKey axis, EPSet several)
  effParamSurface quoteTok (EPProduct (map shown axes))

-- Entries as the reject report renders them: a bare entry as the label, a
-- parameterized one as an atom writes it (`L "pat"`).
export
policyLabels : List (String, EffParamTy) -> List String
policyLabels [] = []
policyLabels ((l, p) :: rest) =
  l ++ effParamSurface quoteTok p :: policyLabels rest

-- ── 7. accept: run the plugin on a sample request with stub capabilities ─────
-- Synthetic stub funDefs that shadow the user-declared platform externs.  Parsed
-- from source so we don't hand-build the `stringConcat`/literal AST.  `logEvent`
-- writes a `   [LOG] <s>\n` line straight to the captured output
-- buffer (eval forces putStr → outputChunks), so the log lines land BEFORE the
-- transform-result line printed afterward.
--
-- The stdlib platform externs (getEnv/runCommand/readFile/writeFile/… — the
-- file/net/env catalog declared in stdlib/runtime.mdk) are native-only: they
-- have NO binding under the tree-walk interpreter, so a plugin that reaches one
-- during this accept-path demo run would panic `unbound identifier: getEnv`.
-- We stub them here as effectful NO-OPS returning a benign placeholder
-- (`None` / `Err ""` / `[]`), so the demo run completes cleanly.  An entry that
-- reaches an extern this list and the interpreter both lack is not run at all
-- (`unprovidedExterns`), so a missing row costs a sample and no verdict.  This ONLY
-- affects check-policy's accept demo; `medaka run` never touches these stubs and
-- keeps its native-only behaviour.  These bodies are eval'd but never
-- typechecked, so `Err ""` serves for EVERY `Result _ a`-returning extern
-- regardless of the Ok payload type.
stubSource : String
stubSource = stringConcat
  [
    "cacheGet req = \"\"\n",
    "cacheSet req result = ()\n",
    "logEvent s = putStr (stringConcat [\"   [LOG] \", s, \"\\n\"])\n",
    -- env
    "getEnv k = None\n",
    "args u = []\n",
    "executablePath u = \"\"\n",
    "currentDir u = Err \"\"\n",
    "environment u = []\n",
    "processIdRaw u = 1\n",
    "hostNameRaw u = \"localhost\"\n",
    "cpuCountRaw u = 1\n",
    -- file read: each file extern takes its path's grant last
    "readFile p g = Err \"\"\n",
    "readFileBytes p g = Err \"\"\n",
    "fileExists p g = False\n",
    "canonicalizePath p g = Err \"\"\n",
    "listDir p g = Err \"\"\n",
    "statFile p g = Err \"\"\n",
    -- file write
    "writeFile p c g = Err \"\"\n",
    "writeFileBytes p b g = Err \"\"\n",
    "appendFile p c g = Err \"\"\n",
    "makeDir p g = Err \"\"\n",
    "removeFile p g = Err \"\"\n",
    "rename o n gs gd = Err \"\"\n",
    "removeDir p g = Err \"\"\n",
    -- exec: the program's grant is last
    "runCommand cmd a g = Err \"\"\n",
    "runCommandBatch cmd j a g = []\n",
    -- net: a host's grant is last
    "netResolve h g = Err \"\"\n",
    "netTcpConnect h p g = Err \"\"\n",
    "netTcpListen h p g = Err \"\"\n",
    "netListenPort fd = Err \"\"\n",
    "netTcpAccept fd = Err \"\"\n",
    "netSend fd b = Err \"\"\n",
    "netRecv fd n = Err \"\"\n",
    "netShutdown fd how = Err \"\"\n",
    "netClose fd = Err \"\"\n",
    "netSetTimeout fd ms = Err \"\"\n",
  ]

sampleRequest : String
sampleRequest = "X-Forwarded-For: 192.168.1.1"

-- Run `fn` on the sample request with stub platform impls, returning the
-- captured stdout (LOG lines) ++ the transform line.  An entry whose type
-- quantifies authorities first takes one grant per authority
-- (EFFECTS-SEMANTICS §8); the sample run grants each the whole domain.
runPlugin : String -> Int -> ElabResult -> String
runPlugin fnName grants elab =
  let stubD = desugar (parse stubSource)
  -- The plugin runs ELABORATED, as `run` does: an interface default reaches an
  -- instance only through the elaboration's disposition table.  The stubs are
  -- plain prelude-level values the evaluator binds after the prelude.
  let (coreE, modulesE) =
    mangleCtorCollisionsPair [] (elab.erCore, elab.erModules)
  let facts = factsOfElab elab
  resetOutput ()
  let rootEnv =
    evalModulesRootEnvFacts
      facts
      (buildStampExterns ())
      (coreE ++ stubD)
      modulesE
  match lookupValue fnName rootEnv
    None => "   (no '" ++ fnName ++ "' binding in output)\n"
    Some fnVal =>
      let granted = fold (f _ => apply f (VList [])) fnVal (replicate grants ())
      let result = apply granted (VString sampleRequest)
      let logged = readOutput ()
      "\{logged}   \{fnName} \{escStr sampleRequest} = \{ppValue result}\n"

-- The externs the sample run of [fnName] reaches and has no binding for: a
-- foreign function of the plugin's own, or a primitive neither the interpreter
-- nor `stubSource` provides.  Reaching one would stop the run, so an entry
-- with any is not run.  The reach is the target check's of what the interpreter
-- evaluates, with the entry in `main`'s place.
unprovidedExterns : String -> TargetInputs -> List String
unprovidedExterns fnName target =
  let stubs = desugar (parse stubSource)
  let provided =
    omFromNames
      (map fst (externBindings ())
        ++ map fst (buildStampExterns ())
        ++ filterMap definedName stubs)
      omEmpty
  let routes =
    reachedExternRoutes
      StartupRoots
      (Some (runtimeUnit, target.tiRuntime))
      target.tiCore
      (startingAt fnName target.tiModules)
  -- A foreign function spelled like a built-in is not the built-in.
  let stubbed (mid, n) =
    omHasKey n provided && (declaresBuiltins mid || isNone (runtimeAbi n))
  unique (map snd (filter (key => not (stubbed key)) (map fst routes)))

definedName : Decl -> Option String
definedName (DFunDef _ n _ _ _ _) = Some n
definedName (DAttrib _ d) = definedName d
definedName _ = None

-- [modules] with the entry module's `main` running [fnName].
startingAt : String -> List (String, List Decl) -> List (String, List Decl)
startingAt "main" modules = modules
startingAt _ [] = []
startingAt fnName [(mid, decls)] =
  let start = DFunDef False "main" [] (EVar fnName) noDeclLoc noBinderId
  [(mid, start :: filter (d => definedName d /= Some "main") decls)]
startingAt fnName (m :: rest) = m :: startingAt fnName rest

-- The report's line when no sample is run.
noSampleRun : String -> Sample
noSampleRun why = NoSample "   no sample run: \{why}\n"

lookupValue : String -> List (String, Value e) -> Option (Value e)
lookupValue _ [] = None
lookupValue k ((n, v) :: rest) = if k == n then Some v else lookupValue k rest

-- ── the analysis `check-policy` and `manifest` share ───────────────────────
-- One elaboration of a loaded, resolve-clean program: the loader's module
-- list, each module DESUGARED, dependency-first with the entry last.  Both
-- verbs read the entry's row from it, so a manifest's claim and a policy
-- verdict over the same target come from one analysis, and the accepted
-- sample run evaluates the same elaborated trees.  The caller refuses on the
-- diagnostics `eaElab` carries before consulting anything else.
--
-- What the entry's verdicts read of a drive, taken straight off it:
-- `tiSchemes` holds the entry module's own schemes FIRST, then the prelude's:
-- `--fn <name>` is arbitrary CLI input looked up directly by bare name
-- (`lookupAssoc` is a first-match scan), so an entry redefinition of a prelude
-- name must win, and a prelude name (`--fn println`) must be present rather
-- than read as effect-free. `tiAutoPrintCall` retains only the diagnostic
-- provenance for a value main's printing wrapper. Admission reads the frozen
-- manifests in `tiOutputs`. The binding rule reads the
-- program the drive read: `tiCore` and `tiModules` are its desugared prelude and
-- module graph (the entry last), and `tiRuntime` is `stdlib/runtime.mdk`, whose
-- externs are the built-ins.  `tiOutputs` is the drive's own outputs, which
-- the effect domains and the grants flag are read from.
--
-- A verdict, a manifest and a policy speak of a label as the project names its
-- module (`driver.loader.moduleNameOf`), and a drive keys a module by its
-- file's identity, so the manifests and the domains of `tiOutputs` are named
-- here, once (`namedOutputs`).  `tiEffectModules` is the names of the modules
-- that declare a label, by key.
public export data TargetInputs = TargetInputs {
  tiSchemes : List (String, Scheme),
  tiEntryDecls : List Decl,
  tiAutoPrintCall : Option Scheme,
  tiCore : List Decl,
  tiModules : List (String, List Decl),
  tiRuntime : List Decl,
  tiOutputs : DriveOutputs,
  tiEffectModules : OrdMap String,
  tiStdlibOwned : List String,
  tiModuleSchemes : List (String, List (String, Scheme)),
}

-- The name of each module of [modules] that declares a label, by its key.
export
effectModules : List (String, List Decl) -> OrdMap String
effectModules modules =
  omFromPairs
    (map
      ((mid, _) => (mid, moduleNameOf mid))
      (filter ((_, decls) => isNonEmptyL (declaredEffects decls)) modules))
    omEmpty

-- The labels [decls] declare.
export
declaredEffects : List Decl -> List String
declaredEffects = flatMap (d => match bareDecl d
  DEffect _ name _ _ _ _ => [name]
  _ => [])

-- [outputs] with each label of a module in [names] named by the module's name.
export
namedOutputs : OrdMap String ->
  List (String, List Decl) ->
  DriveOutputs ->
  DriveOutputs
namedOutputs names modules outputs =
  let namedAtom a = { a | origin = namedOrigin names a.origin }
  let namedDomains =
    flatMap
      ((mid, decls) =>
        filterMap
          (label =>
            map
              (domain => (
                labelKey
                  (EffLabel label (namedOrigin names (OriginModule mid))),
                domain,
              ))
              (lookupAssoc
                (labelKey (EffLabel label (OriginModule mid)))
                outputs.doEffectDomains))
          (declaredEffects decls))
      (filter ((mid, _) => omLookup mid names /= Some mid) modules)
  { outputs |
    doManifests =
      map (m => { m | atoms = map namedAtom m.atoms }) outputs.doManifests,
    doEffectDomains = namedDomains ++ outputs.doEffectDomains,
  }

namedOrigin : OrdMap String -> TyConOrigin -> TyConOrigin
namedOrigin names (OriginModule mid) =
  OriginModule (optionOr mid (omLookup mid names))
namedOrigin _ origin = origin

namedLabel : OrdMap String -> Atom -> Atom
namedLabel names (Atom (EffLabel label origin) authority) =
  Atom (EffLabel label (namedOrigin names origin)) authority

-- The route from the entry module's [start] to what performs [wanted]
-- (`viaChain`), each step as (module, name).  A step into a module of the
-- standard library ends it: what a library function calls is not the program's.
export
effectRoute : TargetInputs ->
  String ->
  List (Atom -> Bool) ->
  List (String, String)
effectRoute analysis start wanted =
  let entry = option "" fst (last analysis.tiModules)
  let (_, units) =
    scopeUnitNames
      (Some (runtimeUnit, analysis.tiRuntime))
      analysis.tiCore
      analysis.tiModules
  let (builtins, modules) = partition (u => u.unitId == runtimeUnit) units
  let primitives =
    flatMap (primitiveAtoms analysis.tiOutputs.doEffectDomains) builtins
  let steps = flatMap unitSteps modules
  let named = omFromPairs (map ((step, key) => (key, step)) steps) omEmpty
  let keyOf =
    omFromPairs (map ((step, key) => (stepText step, key)) steps) omEmpty
  let own = filter (u => not (contains u.unitId analysis.tiStdlibOwned)) modules
  let graph =
    buildCallGraph
      (omFromNames (map fst primitives ++ map snd steps) omEmpty)
      (flatMap (u => map u.scopeDecl u.unitDecls) own)
  let table =
    fnEffectsTable
      (flatMap
        ((mid, schemes) =>
          filterMap
            ((name, scheme) =>
              map
                (key => (key, scheme))
                (omLookup (stepText (mid, name)) keyOf))
            schemes)
        analysis.tiModuleSchemes)
  let performs = omFromPairs primitives table
  match omLookup (stepText (entry, start)) keyOf
    None => [(entry, start)]
    Some key =>
      filterMap
        (k => omLookup k named)
        (viaChain
          (omFromNames (map fst primitives) omEmpty)
          graph
          performs
          key
          (map (namedLabel analysis.tiEffectModules >> _) wanted))

-- The built-ins of the runtime's [unit], each under the name `scopeUnitNames`
-- gives it, with what its declared type performs: every label over its whole
-- domain, since what a call passes is not read here.
primitiveAtoms : List (String, Param) -> ScopedUnit -> List (String, List Atom)
primitiveAtoms domains unit =
  map
    ((name, labels) => (name, map (atomOfLabel domains) labels))
    (externLabels (map unit.scopeDecl unit.unitDecls))

-- Each top-level name of a unit with the one `scopeUnitNames` gives it.
unitSteps : ScopedUnit -> List ((String, String), String)
unitSteps u =
  flatMap
    (d =>
      zipL (map (n => (u.unitId, n)) (topNames d)) (topNames (u.scopeDecl d)))
    u.unitDecls

stepText : (String, String) -> String
stepText (mid, name) = "\{mid}\t\{name}"

public export data EntryAnalysis = EntryAnalysis {
  eaElab : ElabResult,
  eaStdlibDecls : List (String, List Decl),
  eaTarget : TargetInputs,
}

-- [inputs] is the drive's configuration, which the caller decided.  [valueMain]
-- is the drive's value-main candidate: a caller that reports the analysis'
-- diagnostics passes `valueMainCandidate`, so they carry a value `main`'s
-- auto-print obligation.  [executes] names the `async` driver of a caller that
-- runs or emits the elaborated program (`elaborateModulesWithReport`).  [resolved]
-- is the program the drive reads: the prelude it was resolved against and its
-- modules.
export
analyzeProgram : DriveInputs ->
  Bool ->
  Option String ->
  ResolvedProgram ->
  EntryAnalysis
analyzeProgram inputs valueMain executes resolved =
  match analyzeProgramReport inputs valueMain executes resolved
    (analysis, _, _) => analysis

-- `analyzeProgram` handing back its drive's whole report and outputs beside the
-- analysis.
export
analyzeProgramReport : DriveInputs ->
  Bool ->
  Option String ->
  ResolvedProgram ->
  (EntryAnalysis, TcReport, DriveOutputs)
analyzeProgramReport inputs valueMain executes resolved =
  analyzeKeyedReport None inputs valueMain executes resolved

-- `analyzeProgramReport` with the read-only module keys in [keyed] (`elaborateModulesKeyed`), or unkeyed.  The chain key
-- is empty: only a recording drive reads one, and `run` records nothing.
export
analyzeKeyedReport : Option StepKeys ->
  DriveInputs ->
  Bool ->
  Option String ->
  ResolvedProgram ->
  (EntryAnalysis, TcReport, DriveOutputs)
analyzeKeyedReport keyed inputs valueMain executes resolved =
  let rtD = resolvedRuntime resolved
  let coreD = resolvedCore resolved
  let modsD = resolvedModules resolved
  let ((elaborated, report, outputs), rows) = match keyed
    Some keys =>
      elaborateModulesKeyed inputs valueMain executes "" keys resolved
    None => (elaborateModulesWithReport inputs valueMain executes resolved, [])
  let (preludePub, ownPub, _, _) = entrySplit report
  let preludeSchemes = pubSchemes preludePub
  let named = effectModules modsD
  let autoPrintCall =
    if shouldAutoPrintMain outputs.doEntryOutcome coreD modsD then
      lookupAssoc "println" preludeSchemes
    else
      None
  (
    EntryAnalysis {
      eaElab = elaborated,
      eaStdlibDecls =
        if outputs.doServedModules == 0 then
          []
        else
          flatMap
            (row =>
              if omHasKey row.demId inputs.diStdlibOwned then
                [(row.demId, row.demDecls)]
              else
                [])
            rows,
      eaTarget = TargetInputs {
        tiSchemes = pubSchemes ownPub ++ preludeSchemes,
        tiEntryDecls = entryModuleDecls modsD,
        tiAutoPrintCall = autoPrintCall,
        tiCore = coreD,
        tiModules = modsD,
        tiRuntime = rtD,
        tiOutputs = namedOutputs named modsD outputs,
        tiEffectModules = named,
        tiStdlibOwned = omKeys inputs.diStdlibOwned,
        tiModuleSchemes = moduleSchemes report,
      },
    },
    report,
    outputs,
  )

-- The entry module's decls: the last of the loader's dependency-first list.
entryModuleDecls : List (String, List Decl) -> List Decl
entryModuleDecls [] = []
entryModuleDecls [(_, decls)] = decls
entryModuleDecls (_ :: rest) = entryModuleDecls rest

-- ── driver ──────────────────────────────────────────────────────────────────
-- The outcome of a policy check.  Accept carries the verdict header and the
-- sample.  Reject carries the full report; the run never happens.
public export data PolicyOutcome =
  | PolicyAccept String Sample
  | PolicyReject String

-- The run of an accepted entry on the sample request: the report's line when
-- there is none, or the run.  The verdict is the static analysis' alone, and a
-- run-time error ends the process that meets it, so the run belongs in a
-- process whose status the verdict does not take (`sampleReport`).  An entry with
-- no sample is as accepted as one with it.
-- lint-disable-next-line rule-clone-type
public export data Sample = NoSample String | Sample (Unit -> String)

-- The variable that asks a process for the sample run alone, and the target it
-- asks it of.
export
sampleRunEnv : String
sampleRunEnv = "MEDAKA_POLICY_SAMPLE"

-- The report's text for a sample run of [fnName] in [target] that ended as
-- [ended]: what the run printed, or one line that says which run failed and why.
export
sampleReport : String -> String -> Result String (Int, String, String) -> String
sampleReport _ _ (Ok (0, out, _)) = out
sampleReport target fnName ended =
  let why = match ended
    Err e => "\{target}: \{e}"
    Ok (code, _, err) =>
      optionOr
        "\{target}: it ended with status \{intToString code}"
        (find (hasText "runtime error [") (lines err))
  "   the sample run of '\{fnName}' on \{escStr sampleRequest} failed: \{why}\n"

-- The verdict for `fnName` under the `--allow` policy, over an analysis the
-- caller already found free of diagnostics.  The caller prints the report and
-- sets the exit code (0 accept / 1 reject).
export
runCheckPolicy : EntryAnalysis -> String -> String -> PolicyOutcome
runCheckPolicy analysis allowStr fnName = match parsePolicy allowStr
  Err m => PolicyReject "rejected. \{m}\n"
  Ok policy => policyVerdict policy analysis fnName

-- The declared domain of the label [key] names among [atoms]: the shape a
-- report prints the key's grant in.
labelDomain : List (String, Param) -> List FrozenAtom -> String -> Option Param
labelDomain domains atoms key =
  map
    (atom => dtopIn domains (EffLabel atom.label atom.origin))
    (find (atom => atom.label == key || qualifiedLabel atom == key) atoms)

-- Why an admitted program is refused all the same: a key names a module and a label
-- that module does not declare, while an effect of that name in [performed] is
-- granted by the bare label.  The key states a grant for some module's label,
-- so the bare one may be wider than the policy means for this one.  A label of
-- the language is no module's, and only its bare key grants it.
export
unplacedKey : RunPolicy -> TargetInputs -> List FrozenAtom -> Option String
unplacedKey policy analysis performed =
  let placed (mid, label) =
    anyList
      ((key, decls) =>
        omLookup key analysis.tiEffectModules == Some mid
          && contains label (declaredEffects decls))
      analysis.tiModules
  let covered label =
    find (a => a.label == label && policyKey policy a == Some label) performed
  let misread (key, home) =
    if placed home then None else map (a => (key, a)) (covered (snd home))
  match filterMap misread (qualifiedKeys policy)
    [] => None
    (key, atom) :: _ if isBuiltinAtom atom =>
      Some
        "the policy `\{policy.file}` has the key `\"\{key}\"`, and no module of this program declares that label; `\{atom.label}` is the language's own, which only the key `\{atom.label}` grants, so write there what the run may do and take `\"\{key}\"` out"
    (key, atom) :: _ =>
      Some
        "the policy `\{policy.file}` has the key `\"\{key}\"`, and no module of this program declares that label, so it does not say what `\"\{qualifiedLabel atom}\"` is granted; write that key, or take the other out"

export
isBuiltinAtom : FrozenAtom -> Bool
isBuiltinAtom a = match a.origin
  OriginModule _ => False
  _ => True

-- A refused label the file names under `[package.capabilities]` and grants
-- nowhere: the output of `medaka manifest` handed over as a policy.
export
declaredText : RunPolicy -> List FrozenAtom -> String
declaredText policy refused =
  let ungranted a =
    policyKey policy a == None
      && (contains a.label policy.declared
        || contains (qualifiedLabel a) policy.declared)
  match dedup (map (a => a.label) (filter ungranted refused))
    [] => ""
    named =>
      "; `[package.capabilities]` names \{joinWith ", " named}, and that table states what a program needs: a policy grants under `[agent.capabilities]`"

-- The comparison is that of `run --policy` (`policyRefusal`,
-- tools/target_check.mdk): each label of the row is judged against the grant
-- of the key that names it.
policyVerdict : RunPolicy -> EntryAnalysis -> String -> PolicyOutcome
policyVerdict policy analysis fnName =
  let schemes = analysis.eaTarget.tiSchemes
  match (lookupAssoc fnName schemes, hostManifest analysis fnName)
    (Some fnScheme, Ok manifest) =>
      let fnEffects = manifest.atoms
      let outputs = analysis.eaTarget.tiOutputs
      let domains = outputs.doEffectDomains
      let granted = decidingEntries domains policy
      match (
        manifestAllowedBy domains manifest granted,
        unplacedKey policy analysis.eaTarget fnEffects,
      )
        (PolicyAdmitted, Some misplaced) =>
          PolicyReject "rejected. \{misplaced}\n"
        (PolicyAdmitted, None) =>
          let effStr =
            if listIsEmpty fnEffects then
              "pure"
            else
              "<" ++ joinWith ", " (map frozenAtomText fnEffects) ++ ">"
          let header = "accepted. \{fnName} requires only \{effStr}\n"
          -- The sample is a String; only an entry taking and returning one is
          -- run.
          let sample =
            if not (takesAndReturnsString fnScheme) then
              noSampleRun "'\{fnName}' is not a String -> String entry"
            else match unprovidedExterns fnName analysis.eaTarget
              [] => Sample (_ =>
                runPlugin
                  fnName
                  (bindingGrantArity outputs fnName fnScheme)
                  analysis.eaElab)
              names =>
                noSampleRun
                  "'\{fnName}' reaches \{joinWith ", " (map (n => "`\{n}`") names)}, which the sample run does not provide"
          PolicyAccept header sample
        (PolicyRefused _ lines, _) =>
          let admits a = match permitAmong domains a (granted a)
            Permitted => True
            _ => False
          let refused = filter (a => not (admits a)) fnEffects
          let chain =
            effectRoute
              analysis.eaTarget
              fnName
              (map (refusedLike domains granted) refused)
          let header =
            "rejected. \{fnName} requires <\{joinWith ", " (map frozenAtomText fnEffects)}>. Not permitted by policy {\{joinWith ", " (grantLabels (labelDomain domains fnEffects) policy)}}\{declaredText policy refused}\n"
          let via = "   reached via: " ++ joinWith " → " (map snd chain) ++ "\n"
          PolicyReject (header ++ via ++ stringConcat lines)

    (_, Err message) => PolicyReject ("rejected. " ++ message ++ "\n")
    (None, _) => PolicyReject "rejected. no '\{fnName}' entry found\n"

takesAndReturnsString : Scheme -> Bool
takesAndReturnsString (Forall _ _ _ _ _ mono) = match normalize mono
  TFun arg _ res => isStringCon (normalize arg) && isStringCon (normalize res)
  _ => False

isStringCon : Mono -> Bool
isStringCon (TCon "String" _) = True
-- A named argument's type is `String @κ`; the qualifier erases before runtime.
isStringCon (TQual t _) = isStringCon (normalize t)
isStringCon (TVar _ | TCon _ _ | TRigid _ | TApp _ _ | TFun _ _ _ | TEff _ | TAuth _) =
  False

listIsEmpty : List a -> Bool
listIsEmpty [] = True
listIsEmpty _ = False

-- ── capability manifest emission ────────────────────────────────────────────
-- Emit a module's verified capability manifest as a TOML artifact.
-- M(module) = verified-row of the entry point — §7 of EFFECTS-SEMANTICS.md.
--
-- Every effect label is a host capability, so the whole verified row goes in the
-- manifest.
--
-- TOML value rendering:
--   PPrefix (Some s) → key = "s"   (concrete prefix/param as a string value)
--   PUnit / PPrefix None → key = true  (bare ⊤ grant — host decides scope)
--
-- Output order: labels sorted ascending (stable/gateable).
-- Labels already arrive sorted from the canonical atom join.
--
-- M(module) is not embedded in a compiled .wasm binary: backend/wasm_emit.mdk
-- writes no custom section for it.

paramToml : Param -> String
paramToml p = match canonParam p
  PPrefix (Some s) => tomlQuoted s
  PPath (Some s) => tomlQuoted (pathSpelling s)
  PProgram (Some s) => tomlQuoted (programSpelling s)
  PSet (Some xs) => "[\{joinWith ", " (map tomlQuoted xs)}]"
  PProduct ax if not (isSubTop (PProduct ax)) => "{ \{productTomlInline ax} }"  -- WS-4 inline table
  _ => "true"

-- WS-4: render a product's axes as a TOML inline-table body: a Prefix axis →
-- `Host = "…"`, a Set axis → `Method = ["GET", "POST"]`, each under the name
-- the label declares it by, which is the key a policy reads.  Comma-joined.
productTomlInline : List (String, Param) -> String
productTomlInline ax =
  joinWith ", " (map axisToToml (filterList (a => not (isSubTop (snd a))) ax))

axisToToml : (String, Param) -> String
axisToToml (name, PPrefix (Some s)) = "\{name} = \{tomlQuoted s}"
axisToToml (name, PSet (Some xs)) =
  "\{name} = [\{joinWith ", " (map tomlQuoted xs)}]"
axisToToml (name, _) = name ++ " = true"

quoteTok : String -> String
quoteTok s = escStr s

-- The TOML key an atom is written under: its bare spelling, unless another
-- atom of the row spells the same label from a different declaring origin
-- (identity is `(origin, name)`), in which case every atom of that spelling
-- is keyed by its origin, `"mod.Name"` (a builtin keeps the bare name).  A row
-- with no such collision is byte-identical to the bare-keyed manifest; the
-- policy side accepts both spellings (the policy's permitted-atom check).
export
manifestKey : List Atom -> Atom -> String
manifestKey atoms a =
  if labelCollides atoms (atomLabel a) then qualifiedKey a else atomLabel a

labelCollides : List Atom -> String -> Bool
labelCollides atoms name =
  listLen
      (sortUniqS (map atomKey (filterList (b => atomLabel b == name) atoms)))
    > 1

qualifiedKey : Atom -> String
qualifiedKey a = EP.qualifiedKey a

export
unresolvedWhy : Atom -> String
unresolvedWhy a = EP.unresolvedWhy a

joinTomlLines : List String -> String
joinTomlLines [] = ""
joinTomlLines (x :: xs) = "\{x}\n\{joinTomlLines xs}"

-- Parse args for `medaka manifest <file.mdk> [--fn name]`.
-- Default fn name: "main" (the conventional entry point for manifest extraction;
-- differs from check-policy's "transform" which is the plugin convention).
public export data ManifestArgs = ManifestArgs (Option String) String

-- The manifest for `fnName`, read from the same analysis `check-policy`
-- decides its verdict from (`analyzeProgram`), over an analysis the caller
-- already found free of diagnostics.  A name absent from the scheme list is
-- refused; a name whose scheme carries no effect row (a pure/value binding)
-- still emits the bare `[package.capabilities]` header.
export
runManifest : EntryAnalysis -> String -> Result String String
runManifest analysis fnName =
  map frozenManifestToml (hostManifest analysis fnName)

-- The manifest of the entry [name].  A program's `main` is executed, not
-- called by a host: when the drive published its executed manifest, which is
-- the host one joined with what printing a value `main` performs, that is the
-- one read.
hostManifest : EntryAnalysis -> String -> Result String CapabilityManifest
hostManifest analysis name =
  let outputs = analysis.eaTarget.tiOutputs
  let named = filter (r => r.entry.binding == name) outputs.doManifestRequests
  let executed = filter (r => isExecuted r.protocol) named
  let selected =
    if name == "main" && not (isEmpty executed) then
      executed
    else
      filter (r => not (isExecuted r.protocol)) named
  match selected
    [request] =>
      match (lookupManifest
        request
        outputs.doManifestRequests
        outputs.doManifests)
        Published manifest => Ok manifest
        _ => Err "missing checked manifest for '\{name}'"
    [] => Err "no '\{name}' entry requested"
    _ => Err "ambiguous checked manifest for '\{name}'"

isExecuted : InvocationProtocol -> Bool
isExecuted ExecutedMain = True
isExecuted HostInvocation = False

frozenManifestToml : CapabilityManifest -> String
frozenManifestToml manifest =
  let labels = fold indexFrozenLabel Map.empty manifest.atoms
  "[package.capabilities]\n"
    ++ joinTomlLines
      (map
        (frozenAtomToml (frozenKey labels (keyedByModule manifest)))
        manifest.atoms)

-- The key a manifest writes an atom under: its label, with its module in front
-- when two atoms of the manifest share the label or [apart] says the atom is
-- keyed by itself.
frozenKey : Map String (String, Bool) ->
  (FrozenAtom -> Bool) ->
  FrozenAtom ->
  String
frozenKey labels apart a =
  let shared = snd (optionOr ("", False) (FV.get a.label labels))
  let key = if shared || apart a then qualifiedLabel a else a.label
  if key == a.label then key else tomlQuoted key

-- The atoms of [manifest] that are keyed by their module whatever else it
-- holds.  The manifest of an executed `main` is what a policy for the run is
-- written from, and there a bare key is the host's grant; a host that calls an
-- entry gives the entry's labels their meaning, and reads them bare.
keyedByModule : CapabilityManifest -> FrozenAtom -> Bool
keyedByModule manifest a =
  isExecuted manifest.request.protocol && borrowsHostName a

-- Whether [a] is a label a program declares under the name of one the host
-- grants.  Its bare key would read as the host's grant, which a policy copied
-- from the manifest would then hand to the kernel.
borrowsHostName : FrozenAtom -> Bool
borrowsHostName a = match a.origin
  OriginModule _ => isGatedLabel a.label
  _ => False

-- The line of a policy that grants an effect, as the manifest writes it, with
-- the key it stands under.
public export data GrantLine = GrantLine {
  granted : FrozenAtom,
  key : String,
  line : String,
}

-- For each of [wanted], atoms of the manifest [atoms], the line that grants it.
-- [apart] holds of an atom whose label the policy keys by its module already:
-- a bare line would not reach it.
export
capabilityGrants : (FrozenAtom -> Bool) ->
  List FrozenAtom ->
  List FrozenAtom ->
  List GrantLine
capabilityGrants apart atoms wanted =
  let labels = fold indexFrozenLabel Map.empty atoms
  let key = frozenKey labels (a => apart a || borrowsHostName a)
  map
    (a => GrantLine {
      granted = a,
      key = key a,
      line = fst (frozenAtomGrant key a),
    })
    wanted

indexFrozenLabel : Map String (String, Bool) ->
  FrozenAtom ->
  Map String (String, Bool)
indexFrozenLabel labels atom =
  let origin = frozenOrigin atom.origin
  let (first, collision) = optionOr (origin, False) (FV.get atom.label labels)
  FV.insert atom.label (first, collision || first /= origin) labels

frozenOrigin : TyConOrigin -> String
frozenOrigin (OriginModule mid) = "module:" ++ mid
frozenOrigin OriginBuiltin = "builtin"
frozenOrigin OriginUnresolved = "unresolved"

frozenAtomToml : (FrozenAtom -> String) -> FrozenAtom -> String
frozenAtomToml key a = match frozenAtomGrant key a
  (line, []) => line
  (line, vars) => "\{line}  # unresolved: \{frozenVariablesWhy vars}"

-- The line that grants [a], and the authority variables that keep its argument
-- from being written: with any, the line says `true`.
frozenAtomGrant : (FrozenAtom -> String) ->
  FrozenAtom ->
  (String, List FrozenVariable)
frozenAtomGrant key a =
  let label = key a
  match frozenConsts a.authority
    Some ps if anyList pathClimbs ps => (label ++ " = true", [])
    Some [p] => ("\{label} = \{paramToml p}", [])
    Some (ps@(_ :: _ :: _)) =>
      ("\{label} = [\{joinWith ", " (map paramToml ps)}]", [])
    _ => (label ++ " = true", FV.values (frozenVars a.authority Map.empty))

frozenConsts : FrozenAuthority -> Option (List Param)
frozenConsts (FrozenConst p) = Some [p]
frozenConsts (FrozenJoin members) =
  map (flatMap identity) (frozenConstantMembers members)
frozenConsts _ = None

frozenConstantMembers : List FrozenAuthority -> Option (List (List Param))
frozenConstantMembers [] = Some []
frozenConstantMembers (member :: rest) = do
  ps <- frozenConsts member
  more <- frozenConstantMembers rest
  Some (ps :: more)

frozenVarName : FrozenVariable -> String
frozenVarName v = optionOr ("k" ++ intToString v.localId) v.sourceName

frozenVars : FrozenAuthority -> Map Int FrozenVariable -> Map Int FrozenVariable
frozenVars (FrozenVar v) vars = FV.insert v.localId v vars
frozenVars (FrozenJoin members) vars =
  fold (acc a => frozenVars a acc) vars members
frozenVars (FrozenProduct axes) vars =
  fold (acc a => frozenVars (snd a) acc) vars axes
frozenVars (FrozenConst _) vars = vars

frozenVariablesWhy : List FrozenVariable -> String
frozenVariablesWhy vars = match map (v => "`" ++ frozenVarName v ++ "`") vars
  [one] => "authority variable \{one}"
  names => "authority variables \{joinWith ", " names}"

export
frozenAtomText : FrozenAtom -> String
frozenAtomText atom = match atom.authority
  FrozenJoin [] => atom.label ++ " {}"
  FrozenJoin members =>
    joinWith ", " (map (a => atom.label ++ frozenAuthorityText a) members)
  authority => atom.label ++ frozenAuthorityText authority

frozenAuthorityText : FrozenAuthority -> String
frozenAuthorityText (FrozenConst p) = drender p
frozenAuthorityText (FrozenVar v) = " " ++ frozenVarName v
frozenAuthorityText (FrozenJoin []) = " {}"
frozenAuthorityText (FrozenJoin members) =
  " ("
    ++ joinWith " | " (map (a => trimLeft (frozenAuthorityText a)) members)
    ++ ")"
frozenAuthorityText (FrozenProduct axes) =
  " "
    ++ joinWith
      " "
      (map
        (a => "\{fst a}=\{frozenAxisText (snd a)}")
        (filter
          (a => match snd a
            FrozenConst p => not (isSubTop p)
            _ => True)
          axes))

frozenAxisText : FrozenAuthority -> String
frozenAxisText (FrozenConst p) = renderAxisVal p
frozenAxisText (FrozenVar v) = frozenVarName v
frozenAxisText (FrozenJoin []) = "{}"
frozenAxisText (FrozenJoin members) =
  "(" ++ joinWith " | " (map frozenAxisText members) ++ ")"
frozenAxisText authority =
  "(" ++ trimLeft (frozenAuthorityText authority) ++ ")"

-- Render the manifest as --allow tokens for round-trip through check-policy.
-- PPrefix (Some s) → "Label=s"
-- PUnit / PPrefix None → "Label"
-- A set of elements is one token per element.
-- Returns a comma-joined string suitable for --allow.
export
manifestToAllowStr : List Atom -> String
manifestToAllowStr atoms =
  let toks = flatMap atomToAllowToks atoms
  joinWith "," toks

atomToAllowToks : Atom -> List String
atomToAllowToks a =
  let label = atomLabel a
  match authConsts (atomAuth a)
    Some ps if anyList pathClimbs ps => [label]
    Some (ps@(_ :: _)) => map (paramAllowTok label) ps
    _ => [label]

paramAllowTok : String -> Param -> String
paramAllowTok label p = match canonParam p
  PPrefix (Some s) => "\{label}=\{s}"
  PPath (Some s) => "\{label}=\{pathSpelling s}"
  PProgram (Some s) => "\{label}=\{programSpelling s}"
  PSet (Some xs) => "\{label}={\{joinWith "," xs}}"
  PProduct ax if not (isSubTop (PProduct ax)) =>
    "\{label}=\{productAllowRhs ax}"  -- WS-4 round-trip form
  _ => label

-- WS-4: render product axes as a policy `--allow` rhs `Host="…";Method={…}` —
-- `;`-separated so it round-trips through `parsePolicyTok`/`splitComma` (the
-- brace-depth-aware comma split keeps `{…}` intact).
productAllowRhs : List (String, Param) -> String
productAllowRhs ax = joinSemiTok (flatMap axisToAllow ax)

-- A top axis is spelled by leaving it out, as a policy entry spells it.
axisToAllow : (String, Param) -> List String
axisToAllow (name, PPrefix (Some s)) = ["\{name}=\"\{s}\""]
axisToAllow (name, PSet (Some xs)) = ["\{name}={\{joinWith "," xs}}"]
axisToAllow _ = []

joinSemiTok : List String -> String
joinSemiTok xs = joinWith ";" xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "ManifestRequest" true) (mem "ManifestLookup" true) (mem "InvocationProtocol" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "FrozenVariable" false) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "manifestAllowedBy" false) (mem "permitAmong" false) (mem "qualifiedLabel" false))))
(DUse false (UseAlias ("map") "FV"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "target_profile") ((mem "isGatedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "renderAxisVal" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "moduleNameOf" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false "hasText") (mem "lines" false) (mem "stripPrefix" false) (mem "trimAscii" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "AxisGrants" false) (mem "Grant" true) (mem "RunPolicy" true) (mem "decidingEntries" false) (mem "grantEntries" false) (mem "policyKey" false) (mem "qualifiedKeys" false) (mem "readGrantLines" false) (mem "readPolicy" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "canonParam" false) (mem "drender" false) (mem "isSubTop" false) (mem "Param" true) (mem "pathClimbs" false) (mem "pathSpelling" false) (mem "programSpelling" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authConsts" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false) (mem "dtopIn" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "externLabels" false))))
(DUse false (UseAlias ("types" "effect_policy") "EP"))
(DUse false (UseGroup ("types" "effect_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "buildCallGraph" false) (mem "fnEffectsTable" false) (mem "refusedLike" false) (mem "topNames" false) (mem "viaChain" false) (mem "allOk" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomKey" false) (mem "atomLabel" false) (mem "atomAuth" false) (mem "labelKey" false) (mem "Atom" true) (mem "EffLabel" true))))
(DUse false (UseGroup ("ir" "dce") ((mem "ReachRoots" true) (mem "declaresBuiltins" false) (mem "reachedExternRoutes" false) (mem "runtimeUnit" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "effParamSurface" false) (mem "Decl" true) (mem "Expr" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "shouldAutoPrintMain" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "ScopedUnit" true) (mem "mangleCtorCollisionsPair" false) (mem "scopeUnitNames" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "moduleSchemes" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ElabResult" false) (mem "DriveInputs" true) (mem "DriveOutputs" true) (mem "StepKeys" false) (mem "DeclEnvModule" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolvedRuntime" false) (mem "resolvedCore" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesWithReport" false) (mem "elaborateModulesKeyed" false) (mem "entrySplit" false) (mem "pubSchemes" false) (mem "bindingGrantArity" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalModulesRootEnvFacts" false) (mem "buildStampExterns" false) (mem "externBindings" false) (mem "apply" false) (mem "readOutput" false) (mem "resetOutput" false) (mem "ppValue" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "escStr" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "listLen" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "isNonEmptyL" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "mapWithIndex" false) (mem "partition" false) (mem "replicate" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DData Public "PolicyArgs" () ((variant "PolicyArgs" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "splitComma" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitComma" ((PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "s")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "start") (PVar "i") (PVar "open")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "n"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "open")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "{"))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (ELit (LChar "{")) (EVar "open"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "["))) (EApp (EApp (EApp (EVar "opensValue") (EVar "cs")) (EVar "start")) (EVar "i"))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (ELit (LChar "[")) (EVar "open"))) (EIf (EApp (EApp (EVar "closes") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EVar "open")) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "open"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ","))) (EApp (EVar "listIsEmpty") (EVar "open"))) (EBinOp "::" (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "i")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "closes" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "closes" ((PLit (LChar "}")) (PCons (PLit (LChar "{")) PWild)) (EVar "True"))
(DFunDef false "closes" ((PLit (LChar "]")) (PCons (PLit (LChar "[")) PWild)) (EVar "True"))
(DFunDef false "closes" (PWild PWild) (EVar "False"))
(DTypeSig false "opensValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "opensValue" ((PVar "cs") (PVar "start") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "start")) (EVar "False") (EIf (EApp (EVar "isBlank") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "="))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EBinOp "-" (EVar "i0") (ELit (LInt 1))))))
(DTypeSig false "isBlank" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBlank" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))))
(DTypeSig false "unpadded" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unpadded" ((PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "s")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "from" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isBlank") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "from") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "upTo" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "j") (ELit (LInt 0))) (EApp (EVar "isBlank") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "cs")))) (EApp (EVar "upTo") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EApp (EVar "from") (ELit (LInt 0)))) (EApp (EVar "upTo") (EVar "n")))))
(DTypeSig false "sliceStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "sliceStr" ((PVar "cs") (PVar "a") (PVar "b")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "sliceGo") (EVar "cs")) (EVar "a")) (EVar "b")))))
(DTypeSig false "sliceGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "sliceGo" ((PVar "cs") (PVar "a0") (PVar "b")) (ELetGroup ((lgb "go" (clause ((PVar "a")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "a")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "a") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "a0"))))
(DTypeSig false "parsePolicy" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "parsePolicy" ((PVar "s")) (EIf (EApp (EApp (EVar "any") (EVar "opensTable")) (EApp (EVar "lines") (EVar "s"))) (EMatch (EApp (EApp (EVar "readPolicy") (ELit (LString ""))) (EVar "s")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the `--allow` text opens a table, so it is read whole as a policy file")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EVar "Ok") (ERecordUpdate (EVar "policy") ((fa "file" (ELit (LString "--allow")))))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allOk") (EApp (EApp (EVar "map") (EVar "parsePolicyTok")) (EApp (EApp (EVar "filter") (ELam ((PVar "tok")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "tok")) (ELit (LString ""))))) (EApp (EVar "splitComma") (EVar "s")))))) (ELam ((PVar "entries")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "joinedGrants") (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "entries")))) (ELam ((PVar "grants")) (EApp (EVar "Ok") (ERecordCreate "RunPolicy" ((fa "file" (ELit (LString "--allow"))) (fa "grants" (EVar "grants")) (fa "declared" (EListLit))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parsePolicyTok" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))))))
(DFunDef false "parsePolicyTok" ((PVar "spelled")) (EBlock (DoLet false false (PVar "tok") (EApp (EVar "trimAscii") (EVar "spelled"))) (DoLet false false (PVar "read") (EIf (EApp (EApp (EVar "hasText") (ELit (LString "\n"))) (EVar "tok")) (EApp (EVar "grantLines") (EVar "tok")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "unmarked") (EVar "True")) (EVar "tok"))) (ELam (PWild) (EApp (EVar "entryLine") (EVar "tok"))))) (EVar "grantLines")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "optionOr") (EVar "why")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "line 1: "))) (EVar "why"))))) (arm (PVar "grants") () (EVar "grants"))))) (DoExpr (EMatch (EVar "read") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "policy entry '")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PVar "grants") () (EVar "grants"))))))
(DTypeSig false "entryLine" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "entryLine" ((PVar "tok")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "tok"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "splitOnFirstEq") (EVar "cs")) (EVar "n")) (ELit (LInt 0))) (arm (PCon "None") ((GBool (EApp (EVar "isQuoted") (EVar "tok")))) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString " = true"))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = true"))))) (EApp (EVar "keyText") (EVar "tok")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "isQuoted") (EVar "tok")))) (EApp (EVar "Ok") (EVar "tok"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "keyText") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (ELit (LInt 0))) (EVar "i"))))) (ELam ((PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "valueText") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))))) (ELam ((PVar "value")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))))))))))))
(DTypeSig false "keyText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "keyText" ((PVar "key")) (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "no label stands before the `=`"))) (EIf (EApp (EVar "isNamed") (EVar "key")) (EApp (EVar "Ok") (EApp (EVar "tomlQuoted") (EVar "key"))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is no label; write `L`, `L=value` or `module.L=value`, or the whole entry as a manifest prints it, its key in double quotes")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "labelChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "labelChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
(DTypeSig false "isNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNamed" ((PVar "text")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "inName") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EBinOp "&&" (EVar "inName") (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "labelChar") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "/=" (EVar "c") (ELit (LChar ".")))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "False")) (EApp (EVar "chars") (EVar "text")))))
(DTypeSig false "valueText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "valueText" ((PVar "rhs")) (EIf (EBinOp "||" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "rhs")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EVar "rhs"))) (EApp (EVar "Ok") (EVar "rhs")) (EIf (EBinOp "&&" (EApp (EVar "isBraced") (EVar "rhs")) (EApp (EVar "rhsIsProduct") (EVar "rhs"))) (EApp (EVar "Ok") (EVar "rhs")) (EIf (EApp (EVar "isBraced") (EVar "rhs")) (EApp (EVar "membersText") (EVar "rhs")) (EIf (EApp (EVar "rhsIsProduct") (EVar "rhs")) (EApp (EApp (EVar "map") (ELam ((PVar "axes")) (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "axes")))) (ELit (LString " }"))))) (EApp (EVar "allOk") (EApp (EApp (EVar "map") (EVar "axisText")) (EApp (EApp (EVar "filter") (ELam ((PVar "part")) (EBinOp "/=" (EApp (EVar "unpadded") (EVar "part")) (ELit (LString ""))))) (EApp (EVar "splitSemi") (EVar "rhs")))))) (EIf (EVar "otherwise") (EApp (EVar "bareText") (EVar "rhs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "bareText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "bareText" ((PVar "text")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))))) (EApp (EVar "chars") (EVar "text"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "` is no value: a quote or a brace in it is not closed; write the value in double quotes if it holds one")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EVar "tomlQuoted") (EVar "text"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isBraced" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBraced" ((PVar "rhs")) (EBinOp "&&" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "{"))) (EVar "rhs")) (EApp (EApp (EVar "stringEndsWith") (ELit (LString "}"))) (EVar "rhs"))))
(DTypeSig false "membersText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "membersText" ((PVar "braced")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "braced")) (ELit (LInt 1)))) (EVar "braced"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "unpadded") (EVar "inner")) (ELit (LString ""))) (EApp (EVar "Ok") (ELit (LString "[]"))) (EApp (EApp (EVar "map") (ELam ((PVar "members")) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "members")))) (ELit (LString "]"))))) (EApp (EVar "allOk") (EApp (EApp (EVar "map") (ELam ((PVar "written")) (EApp (EApp (EVar "memberText") (EVar "braced")) (EApp (EVar "unpadded") (EVar "written"))))) (EApp (EApp (EVar "splitAt") (ELit (LChar ","))) (EVar "inner")))))))))
(DTypeSig false "memberText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "memberText" ((PVar "braced") (PVar "written")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "written")) (EApp (EVar "Ok") (EVar "written")) (EIf (EBinOp "==" (EVar "written") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "braced"))) (ELit (LString "` has an empty member; write `\"\"` for the empty string")))) (EIf (EVar "otherwise") (EApp (EVar "bareText") (EVar "written")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "axisText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "axisText" ((PVar "spec")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "spec"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "splitOnFirstEq") (EVar "cs")) (EVar "n")) (ELit (LInt 0))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis '")) (EApp (EVar "$core.display") (EApp (EVar "unpadded") (EVar "spec")))) (ELit (LString "' has no value; write `"))) (EApp (EVar "$core.display") (EApp (EVar "unpadded") (EVar "spec")))) (ELit (LString "=…`, or leave the axis out for its whole domain"))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "axis") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (ELit (LInt 0))) (EVar "i")))) (DoLet false false (PVar "value") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "axis") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isNamed") (EVar "axis")))) (EApp (EApp (EVar "hasText") (ELit (LString "."))) (EVar "axis"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "` is no axis name")))) (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis '")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "' has no value; write `"))) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "=…`, or leave the axis out for its whole domain")))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "axis")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (EApp (EVar "axisValueText") (EVar "value"))))))))))))
(DTypeSig false "axisValueText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "axisValueText" ((PVar "value")) (EIf (EBinOp "||" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "value")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EVar "value"))) (EApp (EVar "Ok") (EVar "value")) (EIf (EApp (EVar "isBraced") (EVar "value")) (EApp (EVar "membersText") (EVar "value")) (EIf (EVar "otherwise") (EApp (EVar "bareText") (EVar "value")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "joinedGrants" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))))))
(DFunDef false "joinedGrants" ((PVar "entries")) (EBlock (DoLet false true (PVar "add") (ELam ((PTuple (PVar "order") (PVar "byKey"))) (ELam ((PTuple (PVar "key") (PVar "grant"))) (EMatch (EApp (EApp (EVar "FV.get") (EVar "key")) (EVar "byKey")) (arm (PCon "None") () (ETuple (EBinOp "::" (EVar "key") (EVar "order")) (EApp (EApp (EApp (EVar "FV.insert") (EVar "key")) (EListLit (EVar "grant"))) (EVar "byKey")))) (arm (PCon "Some" (PVar "later")) () (ETuple (EVar "order") (EApp (EApp (EApp (EVar "FV.insert") (EVar "key")) (EBinOp "::" (EVar "grant") (EVar "later"))) (EVar "byKey")))))))) (DoLet false false (PTuple (PVar "order") (PVar "byKey")) (EApp (EApp (EApp (EVar "fold") (EVar "add")) (ETuple (EListLit) (EVar "FV.empty"))) (EVar "entries"))) (DoLet false true (PVar "joined") (ELam ((PVar "key")) (EApp (EApp (EVar "map") (ELam ((PVar "grant")) (ETuple (EVar "key") (EVar "grant")))) (EApp (EApp (EVar "joinGrants") (EVar "key")) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "FV.get") (EVar "key")) (EVar "byKey")))))))) (DoExpr (EApp (EVar "allOk") (EApp (EApp (EVar "map") (EVar "joined")) (EApp (EVar "reverse") (EVar "order")))))))
(DTypeSig false "joinGrants" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "joinGrants" (PWild (PList (PVar "only"))) (EApp (EVar "Ok") (EVar "only")))
(DFunDef false "joinGrants" ((PVar "key") (PVar "grants")) (EIf (EApp (EApp (EVar "any") (EVar "isWhole")) (EVar "grants")) (EApp (EVar "Ok") (EVar "Whole")) (EIf (EVar "otherwise") (EMatch (ETuple (EApp (EApp (EVar "traverse") (EVar "elementsOf")) (EVar "grants")) (EApp (EApp (EVar "traverse") (EVar "tablesOf")) (EVar "grants"))) (arm (PTuple (PCon "Some" (PVar "elements")) PWild) () (EApp (EVar "Ok") (EApp (EVar "Elements") (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "elements"))))) (arm (PTuple PWild (PCon "Some" (PVar "tables"))) () (EApp (EVar "Ok") (EApp (EVar "Tables") (EApp (EVar "FV.fromList") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "axes")) (ETuple (EApp (EVar "intToString") (EVar "i")) (EVar "axes")))) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "tables"))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is granted both values and tables of axes; write each value as a table of its axis, `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = [{ Axis = \"value\" }, { … }]`")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isWhole" (TyFun (TyCon "Grant") (TyCon "Bool")))
(DFunDef false "isWhole" ((PCon "Whole")) (EVar "True"))
(DFunDef false "isWhole" (PWild) (EVar "False"))
(DTypeSig false "elementsOf" (TyFun (TyCon "Grant") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "elementsOf" ((PCon "Elements" (PVar "elements"))) (EApp (EVar "Some") (EVar "elements")))
(DFunDef false "elementsOf" (PWild) (EVar "None"))
(DTypeSig false "tablesOf" (TyFun (TyCon "Grant") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "AxisGrants")))))
(DFunDef false "tablesOf" ((PCon "Axes" (PVar "axes"))) (EApp (EVar "Some") (EListLit (EVar "axes"))))
(DFunDef false "tablesOf" ((PCon "Tables" (PVar "tables"))) (EApp (EVar "Some") (EApp (EVar "FV.values") (EVar "tables"))))
(DFunDef false "tablesOf" (PWild) (EVar "None"))
(DTypeSig false "isQuoted" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isQuoted" ((PVar "key")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "key")))
(DTypeSig false "grantLines" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))))))
(DFunDef false "grantLines" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allOk") (EApp (EApp (EVar "map") (EVar "readableLine")) (EApp (EVar "lines") (EVar "text"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readGrantLines") (EVar "text"))) (ELam ((PVar "policy")) (EApp (EVar "Ok") (EFieldAccess (EVar "policy") "grants")))))))
(DTypeSig false "opensTable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensTable" ((PVar "line")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EApp (EVar "trimAscii") (EVar "line"))))
(DTypeSig false "readableLine" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "readableLine" ((PVar "line")) (EIf (EApp (EVar "opensTable") (EVar "line")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EVar "line")))) (ELit (LString "` opens a table, which is read where the whole `--allow` text is a policy file: there a line begins with it, and here a comma stands before it")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "unmarked") (EVar "False")) (EVar "line")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unmarked" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "unmarked" ((PVar "primes") (PVar "text")) (EMatch (EApp (EApp (EVar "markOutsideQuotes") (EVar "primes")) (EApp (EVar "stringToChars") (EVar "text"))) (arm (PCon "Some" (PLit (LChar "#"))) () (EApp (EVar "Err") (ELit (LString "a `#` comment is not read in `--allow`; take it out, or put the `#` in double quotes if it is part of a key or a value")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "a single-quoted key or string is not read in `--allow`; write it in double quotes")))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "splitAt" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitAt" ((PVar "sep") (PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "s")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "start") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "n"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EVar "start")) (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "sep")) (EBinOp "::" (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "i")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "splitSemi" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitSemi" () (EApp (EVar "splitAt") (ELit (LChar ";"))))
(DTypeSig false "rhsIsProduct" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "rhsIsProduct" ((PVar "rhs")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "splitOnFirstEq") (EApp (EVar "stringToChars") (EVar "rhs"))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (EVar "rhs")))) (ELit (LInt 0)))))
(DTypeSig false "afterQuote" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "afterQuote" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "markOutsideQuotes" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "Option") (TyCon "Char")))))
(DFunDef false "markOutsideQuotes" ((PVar "primes") (PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "primed" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EVar "primes") (EBinOp ">" (EVar "i") (ELit (LInt 0)))) (EApp (EVar "primeBase") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "#"))) (EApp (EVar "Some") (ELit (LChar "#"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "'"))) (EApp (EVar "not") (EApp (EVar "primed") (EVar "i")))) (EApp (EVar "Some") (ELit (LChar "'"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "primeBase" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "primeBase" ((PVar "c")) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LChar "."))) (EApp (EVar "labelChar") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))))
(DTypeSig false "splitOnFirstEq" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "splitOnFirstEq" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "="))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "grantLabels" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "grantLabels" ((PVar "domainOf") (PVar "policy")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "grant"))) (EApp (EApp (EApp (EVar "grantTexts") (EApp (EApp (EVar "optionOr") (EVar "PUnit")) (EApp (EVar "domainOf") (EVar "key")))) (EVar "key")) (EVar "grant")))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig false "grantTexts" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantTexts" ((PVar "domain") (PVar "key") (PVar "grant")) (EBlock (DoLet false false (PVar "shown") (EApp (EVar "shownKey") (EVar "key"))) (DoExpr (EMatch (EVar "grant") (arm (PCon "Whole") () (EListLit (EVar "shown"))) (arm (PCon "Elements" (PList)) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " {}"))))) (arm (PCon "Elements" (PVar "elements")) () (EApp (EVar "policyLabels") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (ETuple (EVar "shown") (EVar "entry")))) (EApp (EApp (EVar "grantEntries") (EVar "domain")) (EApp (EVar "Elements") (EVar "elements")))))) (arm (PCon "Axes" (PVar "axes")) () (EListLit (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (arm (PCon "Tables" (PVar "tables")) () (EApp (EApp (EVar "map") (ELam ((PVar "axes")) (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (EApp (EVar "FV.values") (EVar "tables"))))))))
(DTypeSig false "shownKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownKey" ((PVar "key")) (EIf (EApp (EVar "isNamed") (EVar "key")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))
(DTypeSig false "tableText" (TyFun (TyCon "Param") (TyFun (TyCon "AxisGrants") (TyCon "String"))))
(DFunDef false "tableText" ((PVar "domain") (PVar "axes")) (EBlock (DoLet false false (PVar "schema") (EMatch (EVar "domain") (arm (PCon "PProduct" (PVar "declared")) () (EVar "declared")) (arm PWild () (EListLit)))) (DoLet false true (PVar "shown") (ELam ((PTuple (PVar "axis") (PVar "elements"))) (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EVar "EPTop"))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) (PCon "Some" (PCon "PSet" PWild))) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EListLit (EVar "one"))))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPLit") (EVar "one")))) (arm (PTuple (PCon "Some" (PVar "several")) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EVar "several"))))))) (DoExpr (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (EVar "shown")) (EVar "axes")))))))
(DTypeSig true "policyLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "policyLabels" ((PList)) (EListLit))
(DFunDef false "policyLabels" ((PCons (PTuple (PVar "l") (PVar "p")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EVar "l") (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EVar "p"))) (EApp (EVar "policyLabels") (EVar "rest"))))
(DTypeSig false "stubSource" (TyCon "String"))
(DFunDef false "stubSource" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "cacheGet req = \"\"\n")) (ELit (LString "cacheSet req result = ()\n")) (ELit (LString "logEvent s = putStr (stringConcat [\"   [LOG] \", s, \"\\n\"])\n")) (ELit (LString "getEnv k = None\n")) (ELit (LString "args u = []\n")) (ELit (LString "executablePath u = \"\"\n")) (ELit (LString "currentDir u = Err \"\"\n")) (ELit (LString "environment u = []\n")) (ELit (LString "processIdRaw u = 1\n")) (ELit (LString "hostNameRaw u = \"localhost\"\n")) (ELit (LString "cpuCountRaw u = 1\n")) (ELit (LString "readFile p g = Err \"\"\n")) (ELit (LString "readFileBytes p g = Err \"\"\n")) (ELit (LString "fileExists p g = False\n")) (ELit (LString "canonicalizePath p g = Err \"\"\n")) (ELit (LString "listDir p g = Err \"\"\n")) (ELit (LString "statFile p g = Err \"\"\n")) (ELit (LString "writeFile p c g = Err \"\"\n")) (ELit (LString "writeFileBytes p b g = Err \"\"\n")) (ELit (LString "appendFile p c g = Err \"\"\n")) (ELit (LString "makeDir p g = Err \"\"\n")) (ELit (LString "removeFile p g = Err \"\"\n")) (ELit (LString "rename o n gs gd = Err \"\"\n")) (ELit (LString "removeDir p g = Err \"\"\n")) (ELit (LString "runCommand cmd a g = Err \"\"\n")) (ELit (LString "runCommandBatch cmd j a g = []\n")) (ELit (LString "netResolve h g = Err \"\"\n")) (ELit (LString "netTcpConnect h p g = Err \"\"\n")) (ELit (LString "netTcpListen h p g = Err \"\"\n")) (ELit (LString "netListenPort fd = Err \"\"\n")) (ELit (LString "netTcpAccept fd = Err \"\"\n")) (ELit (LString "netSend fd b = Err \"\"\n")) (ELit (LString "netRecv fd n = Err \"\"\n")) (ELit (LString "netShutdown fd how = Err \"\"\n")) (ELit (LString "netClose fd = Err \"\"\n")) (ELit (LString "netSetTimeout fd ms = Err \"\"\n")))))
(DTypeSig false "sampleRequest" (TyCon "String"))
(DFunDef false "sampleRequest" () (ELit (LString "X-Forwarded-For: 192.168.1.1")))
(DTypeSig false "runPlugin" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ElabResult") (TyCon "String")))))
(DFunDef false "runPlugin" ((PVar "fnName") (PVar "grants") (PVar "elab")) (EBlock (DoLet false false (PVar "stubD") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PTuple (PVar "coreE") (PVar "modulesE")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "facts")) (EApp (EVar "buildStampExterns") (ELit LUnit))) (EBinOp "++" (EVar "coreE") (EVar "stubD"))) (EVar "modulesE"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupValue") (EVar "fnName")) (EVar "rootEnv")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "   (no '")) (EVar "fnName")) (ELit (LString "' binding in output)\n")))) (arm (PCon "Some" (PVar "fnVal")) () (EBlock (DoLet false false (PVar "granted") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "f") PWild) (EApp (EApp (EVar "apply") (EVar "f")) (EApp (EVar "VList") (EListLit))))) (EVar "fnVal")) (EApp (EApp (EVar "replicate") (EVar "grants")) (ELit LUnit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "apply") (EVar "granted")) (EApp (EVar "VString") (EVar "sampleRequest")))) (DoLet false false (PVar "logged") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "logged"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "result")))) (ELit (LString "\n"))))))))))
(DTypeSig false "unprovidedExterns" (TyFun (TyCon "String") (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unprovidedExterns" ((PVar "fnName") (PVar "target")) (EBlock (DoLet false false (PVar "stubs") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PVar "provided") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "externBindings") (ELit LUnit))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "buildStampExterns") (ELit LUnit)))) (EApp (EApp (EVar "filterMap") (EVar "definedName")) (EVar "stubs")))) (EVar "omEmpty"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "StartupRoots")) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "target") "tiRuntime")))) (EFieldAccess (EVar "target") "tiCore")) (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EFieldAccess (EVar "target") "tiModules")))) (DoLet false true (PVar "stubbed") (ELam ((PTuple (PVar "mid") (PVar "n"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "provided")) (EBinOp "||" (EApp (EVar "declaresBuiltins") (EVar "mid")) (EApp (EVar "isNone") (EApp (EVar "runtimeAbi") (EVar "n"))))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EApp (EVar "not") (EApp (EVar "stubbed") (EVar "key"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "routes"))))))))
(DTypeSig false "definedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "definedName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "definedName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definedName") (EVar "d")))
(DFunDef false "definedName" (PWild) (EVar "None"))
(DTypeSig false "startingAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "startingAt" ((PLit (LString "main")) (PVar "modules")) (EVar "modules"))
(DFunDef false "startingAt" (PWild (PList)) (EListLit))
(DFunDef false "startingAt" ((PVar "fnName") (PList (PTuple (PVar "mid") (PVar "decls")))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "EVar") (EVar "fnName"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (DoExpr (EListLit (ETuple (EVar "mid") (EBinOp "::" (EVar "start") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "/=" (EApp (EVar "definedName") (EVar "d")) (EApp (EVar "Some") (ELit (LString "main")))))) (EVar "decls"))))))))
(DFunDef false "startingAt" ((PVar "fnName") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EVar "rest"))))
(DTypeSig false "noSampleRun" (TyFun (TyCon "String") (TyCon "Sample")))
(DFunDef false "noSampleRun" ((PVar "why")) (EApp (EVar "NoSample") (EBinOp "++" (EBinOp "++" (ELit (LString "   no sample run: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n")))))
(DTypeSig false "lookupValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupValue" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupValue" ((PVar "k") (PCons (PTuple (PVar "n") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupValue") (EVar "k")) (EVar "rest"))))
(DData Public "TargetInputs" () ((variant "TargetInputs" (ConNamed (field "tiSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "tiEntryDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiAutoPrintCall" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "tiCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "tiRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiOutputs" (TyCon "DriveOutputs")) (field "tiEffectModules" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tiStdlibOwned" (TyApp (TyCon "List") (TyCon "String"))) (field "tiModuleSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))) ())
(DTypeSig true "effectModules" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "effectModules" ((PVar "modules")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (EApp (EVar "moduleNameOf") (EVar "mid"))))) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "declaredEffects") (EVar "decls"))))) (EVar "modules")))) (EVar "omEmpty")))
(DTypeSig true "declaredEffects" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredEffects" () (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))))
(DTypeSig true "namedOutputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "namedOutputs" ((PVar "names") (PVar "modules") (PVar "outputs")) (EBlock (DoLet false true (PVar "namedAtom") (ELam ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "origin" (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EFieldAccess (EVar "a") "origin"))))))) (DoLet false false (PVar "namedDomains") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "label")) (EApp (EApp (EVar "map") (ELam ((PVar "domain")) (ETuple (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EVar "domain")))) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EFieldAccess (EVar "outputs") "doEffectDomains"))))) (EApp (EVar "declaredEffects") (EVar "decls"))))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")) (EApp (EVar "Some") (EVar "mid"))))) (EVar "modules")))) (DoExpr (ERecordUpdate (EVar "outputs") ((fa "doManifests" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ERecordUpdate (EVar "m") ((fa "atoms" (EApp (EApp (EVar "map") (EVar "namedAtom")) (EFieldAccess (EVar "m") "atoms"))))))) (EFieldAccess (EVar "outputs") "doManifests"))) (fa "doEffectDomains" (EBinOp "++" (EVar "namedDomains") (EFieldAccess (EVar "outputs") "doEffectDomains"))))))))
(DTypeSig false "namedOrigin" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))
(DFunDef false "namedOrigin" ((PVar "names") (PCon "OriginModule" (PVar "mid"))) (EApp (EVar "OriginModule") (EApp (EApp (EVar "optionOr") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")))))
(DFunDef false "namedOrigin" (PWild (PVar "origin")) (EVar "origin"))
(DTypeSig false "namedLabel" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Atom") (TyCon "Atom"))))
(DFunDef false "namedLabel" ((PVar "names") (PCon "Atom" (PCon "EffLabel" (PVar "label") (PVar "origin")) (PVar "authority"))) (EApp (EApp (EVar "Atom") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EVar "origin")))) (EVar "authority")))
(DTypeSig true "effectRoute" (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "effectRoute" ((PVar "analysis") (PVar "start") (PVar "wanted")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "fst")) (EApp (EVar "last") (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false false (PTuple PWild (PVar "units")) (EApp (EApp (EApp (EVar "scopeUnitNames") (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoLet false false (PTuple (PVar "builtins") (PVar "modules")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EFieldAccess (EVar "u") "unitId") (EVar "runtimeUnit")))) (EVar "units"))) (DoLet false false (PVar "primitives") (EApp (EApp (EVar "flatMap") (EApp (EVar "primitiveAtoms") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains"))) (EVar "builtins"))) (DoLet false false (PVar "steps") (EApp (EApp (EVar "flatMap") (EVar "unitSteps")) (EVar "modules"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EVar "key") (EVar "step")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "keyOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EApp (EVar "stepText") (EVar "step")) (EVar "key")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "u") "unitId")) (EFieldAccess (EVar "analysis") "tiStdlibOwned"))))) (EVar "modules"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "buildCallGraph") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "primitives")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "steps")))) (EVar "omEmpty"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EApp (EApp (EVar "map") (EFieldAccess (EVar "u") "scopeDecl")) (EFieldAccess (EVar "u") "unitDecls")))) (EVar "own")))) (DoLet false false (PVar "table") (EApp (EVar "fnEffectsTable") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "schemes"))) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "scheme")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "mid") (EVar "name")))) (EVar "keyOf"))))) (EVar "schemes")))) (EFieldAccess (EVar "analysis") "tiModuleSchemes")))) (DoLet false false (PVar "performs") (EApp (EApp (EVar "omFromPairs") (EVar "primitives")) (EVar "table"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "entry") (EVar "start")))) (EVar "keyOf")) (arm (PCon "None") () (EListLit (ETuple (EVar "entry") (EVar "start")))) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "named")))) (EApp (EApp (EApp (EApp (EApp (EVar "viaChain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "primitives"))) (EVar "omEmpty"))) (EVar "graph")) (EVar "performs")) (EVar "key")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp ">>" (EApp (EVar "namedLabel") (EFieldAccess (EVar "analysis") "tiEffectModules")) (EVar "$sec$s")))) (EVar "wanted")))))))))
(DTypeSig false "primitiveAtoms" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "primitiveAtoms" ((PVar "domains") (PVar "unit")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "labels"))) (ETuple (EVar "name") (EApp (EApp (EVar "map") (EApp (EVar "atomOfLabel") (EVar "domains"))) (EVar "labels"))))) (EApp (EVar "externLabels") (EApp (EApp (EVar "map") (EFieldAccess (EVar "unit") "scopeDecl")) (EFieldAccess (EVar "unit") "unitDecls")))))
(DTypeSig false "unitSteps" (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "unitSteps" ((PVar "u")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "zipL") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "u") "unitId") (EVar "n")))) (EApp (EVar "topNames") (EVar "d")))) (EApp (EVar "topNames") (EApp (EFieldAccess (EVar "u") "scopeDecl") (EVar "d")))))) (EFieldAccess (EVar "u") "unitDecls")))
(DTypeSig false "stepText" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "stepText" ((PTuple (PVar "mid") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DData Public "EntryAnalysis" () ((variant "EntryAnalysis" (ConNamed (field "eaElab" (TyCon "ElabResult")) (field "eaStdlibDecls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "eaTarget" (TyCon "TargetInputs"))))) ())
(DTypeSig true "analyzeProgram" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyCon "EntryAnalysis"))))))
(DFunDef false "analyzeProgram" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EMatch (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (arm (PTuple (PVar "analysis") PWild PWild) () (EVar "analysis"))))
(DTypeSig true "analyzeProgramReport" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "analyzeProgramReport" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeKeyedReport") (EVar "None")) (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")))
(DTypeSig true "analyzeKeyedReport" (TyFun (TyApp (TyCon "Option") (TyCon "StepKeys")) (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "analyzeKeyedReport" ((PVar "keyed") (PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EBlock (DoLet false false (PVar "rtD") (EApp (EVar "resolvedRuntime") (EVar "resolved"))) (DoLet false false (PVar "coreD") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "modsD") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "elaborated") (PVar "report") (PVar "outputs")) (PVar "rows")) (EMatch (EVar "keyed") (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesKeyed") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (EListLit))))) (DoLet false false (PTuple (PVar "preludePub") (PVar "ownPub") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "preludeSchemes") (EApp (EVar "pubSchemes") (EVar "preludePub"))) (DoLet false false (PVar "named") (EApp (EVar "effectModules") (EVar "modsD"))) (DoLet false false (PVar "autoPrintCall") (EIf (EApp (EApp (EApp (EVar "shouldAutoPrintMain") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "coreD")) (EVar "modsD")) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "println"))) (EVar "preludeSchemes")) (EVar "None"))) (DoExpr (ETuple (ERecordCreate "EntryAnalysis" ((fa "eaElab" (EVar "elaborated")) (fa "eaStdlibDecls" (EIf (EBinOp "==" (EFieldAccess (EVar "outputs") "doServedModules") (ELit (LInt 0))) (EListLit) (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "demId")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EListLit (ETuple (EFieldAccess (EVar "row") "demId") (EFieldAccess (EVar "row") "demDecls"))) (EListLit)))) (EVar "rows")))) (fa "eaTarget" (ERecordCreate "TargetInputs" ((fa "tiSchemes" (EBinOp "++" (EApp (EVar "pubSchemes") (EVar "ownPub")) (EVar "preludeSchemes"))) (fa "tiEntryDecls" (EApp (EVar "entryModuleDecls") (EVar "modsD"))) (fa "tiAutoPrintCall" (EVar "autoPrintCall")) (fa "tiCore" (EVar "coreD")) (fa "tiModules" (EVar "modsD")) (fa "tiRuntime" (EVar "rtD")) (fa "tiOutputs" (EApp (EApp (EApp (EVar "namedOutputs") (EVar "named")) (EVar "modsD")) (EVar "outputs"))) (fa "tiEffectModules" (EVar "named")) (fa "tiStdlibOwned" (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "tiModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "report")))))))) (EVar "report") (EVar "outputs")))))
(DTypeSig false "entryModuleDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "entryModuleDecls" ((PList)) (EListLit))
(DFunDef false "entryModuleDecls" ((PList (PTuple PWild (PVar "decls")))) (EVar "decls"))
(DFunDef false "entryModuleDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModuleDecls") (EVar "rest")))
(DData Public "PolicyOutcome" () ((variant "PolicyAccept" (ConPos (TyCon "String") (TyCon "Sample"))) (variant "PolicyReject" (ConPos (TyCon "String")))) ())
(DData Public "Sample" () ((variant "NoSample" (ConPos (TyCon "String"))) (variant "Sample" (ConPos (TyFun (TyCon "Unit") (TyCon "String"))))) ())
(DTypeSig true "sampleRunEnv" (TyCon "String"))
(DFunDef false "sampleRunEnv" () (ELit (LString "MEDAKA_POLICY_SAMPLE")))
(DTypeSig true "sampleReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "sampleReport" (PWild PWild (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild))) (EVar "out"))
(DFunDef false "sampleReport" ((PVar "target") (PVar "fnName") (PVar "ended")) (EBlock (DoLet false false (PVar "why") (EMatch (EVar "ended") (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": it ended with status "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "")))) (EApp (EApp (EVar "find") (EApp (EVar "hasText") (ELit (LString "runtime error [")))) (EApp (EVar "lines") (EVar "err"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "   the sample run of '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' on "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " failed: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n"))))))
(DTypeSig true "runCheckPolicy" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "runCheckPolicy" ((PVar "analysis") (PVar "allowStr") (PVar "fnName")) (EMatch (EApp (EVar "parsePolicy") (EVar "allowStr")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EApp (EApp (EVar "policyVerdict") (EVar "policy")) (EVar "analysis")) (EVar "fnName")))))
(DTypeSig false "labelDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))))))
(DFunDef false "labelDomain" ((PVar "domains") (PVar "atoms") (PVar "key")) (EApp (EApp (EVar "map") (ELam ((PVar "atom")) (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "atom") "label")) (EFieldAccess (EVar "atom") "origin"))))) (EApp (EApp (EVar "find") (ELam ((PVar "atom")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "key")) (EBinOp "==" (EApp (EVar "qualifiedLabel") (EVar "atom")) (EVar "key"))))) (EVar "atoms"))))
(DTypeSig true "unplacedKey" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unplacedKey" ((PVar "policy") (PVar "analysis") (PVar "performed")) (EBlock (DoLet false true (PVar "placed") (ELam ((PTuple (PVar "mid") (PVar "label"))) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "key") (PVar "decls"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "analysis") "tiEffectModules")) (EApp (EVar "Some") (EVar "mid"))) (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "declaredEffects") (EVar "decls")))))) (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false true (PVar "covered") (ELam ((PVar "label")) (EApp (EApp (EVar "find") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (EVar "label")) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EVar "label")))))) (EVar "performed")))) (DoLet false true (PVar "misread") (ELam ((PTuple (PVar "key") (PVar "home"))) (EIf (EApp (EVar "placed") (EVar "home")) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EVar "key") (EVar "a")))) (EApp (EVar "covered") (EApp (EVar "snd") (EVar "home"))))))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "misread")) (EApp (EVar "qualifiedKeys") (EVar "policy"))) (arm (PList) () (EVar "None")) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) ((GBool (EApp (EVar "isBuiltinAtom") (EVar "atom")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label; `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` is the language's own, which only the key `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` grants, so write there what the run may do and take `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"` out"))))) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label, so it does not say what `\""))) (EApp (EVar "$core.display") (EApp (EVar "qualifiedLabel") (EVar "atom")))) (ELit (LString "\"` is granted; write that key, or take the other out")))))))))
(DTypeSig true "isBuiltinAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isBuiltinAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig true "declaredText" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "declaredText" ((PVar "policy") (PVar "refused")) (EBlock (DoLet false true (PVar "ungranted") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EVar "None")) (EBinOp "||" (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EFieldAccess (EVar "policy") "declared")) (EApp (EApp (EVar "contains") (EApp (EVar "qualifiedLabel") (EVar "a"))) (EFieldAccess (EVar "policy") "declared")))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "label"))) (EApp (EApp (EVar "filter") (EVar "ungranted")) (EVar "refused")))) (arm (PList) () (ELit (LString ""))) (arm (PVar "named") () (EBinOp "++" (EBinOp "++" (ELit (LString "; `[package.capabilities]` names ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ", and that table states what a program needs: a policy grants under `[agent.capabilities]`"))))))))
(DTypeSig false "policyVerdict" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "policyVerdict" ((PVar "policy") (PVar "analysis") (PVar "fnName")) (EBlock (DoLet false false (PVar "schemes") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiSchemes")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "fnName")) (EVar "schemes")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))) (arm (PTuple (PCon "Some" (PVar "fnScheme")) (PCon "Ok" (PVar "manifest"))) () (EBlock (DoLet false false (PVar "fnEffects") (EFieldAccess (EVar "manifest") "atoms")) (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "domains") (EFieldAccess (EVar "outputs") "doEffectDomains")) (DoLet false false (PVar "granted") (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "manifestAllowedBy") (EVar "domains")) (EVar "manifest")) (EVar "granted")) (EApp (EApp (EApp (EVar "unplacedKey") (EVar "policy")) (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnEffects"))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "Some" (PVar "misplaced"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "misplaced"))) (ELit (LString "\n"))))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "None")) () (EBlock (DoLet false false (PVar "effStr") (EIf (EApp (EVar "listIsEmpty") (EVar "fnEffects")) (ELit (LString "pure")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "frozenAtomText")) (EVar "fnEffects")))) (ELit (LString ">"))))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "accepted. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires only "))) (EApp (EVar "$core.display") (EVar "effStr"))) (ELit (LString "\n")))) (DoLet false false (PVar "sample") (EIf (EApp (EVar "not") (EApp (EVar "takesAndReturnsString") (EVar "fnScheme"))) (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' is not a String -> String entry")))) (EMatch (EApp (EApp (EVar "unprovidedExterns") (EVar "fnName")) (EFieldAccess (EVar "analysis") "eaTarget")) (arm (PList) () (EApp (EVar "Sample") (ELam (PWild) (EApp (EApp (EApp (EVar "runPlugin") (EVar "fnName")) (EApp (EApp (EApp (EVar "bindingGrantArity") (EVar "outputs")) (EVar "fnName")) (EVar "fnScheme"))) (EFieldAccess (EVar "analysis") "eaElab"))))) (arm (PVar "names") () (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' reaches "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names"))))) (ELit (LString ", which the sample run does not provide")))))))) (DoExpr (EApp (EApp (EVar "PolicyAccept") (EVar "header")) (EVar "sample"))))) (arm (PTuple (PCon "PolicyRefused" PWild (PVar "lines")) PWild) () (EBlock (DoLet false true (PVar "admits") (ELam ((PVar "a")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "a")) (EApp (EVar "granted") (EVar "a"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "admits") (EVar "a"))))) (EVar "fnEffects"))) (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "effectRoute") (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnName")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "refusedLike") (EVar "domains")) (EVar "granted"))) (EVar "refused")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires <"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "frozenAtomText")) (EVar "fnEffects"))))) (ELit (LString ">. Not permitted by policy {"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "grantLabels") (EApp (EApp (EVar "labelDomain") (EVar "domains")) (EVar "fnEffects"))) (EVar "policy"))))) (ELit (LString "}"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString "\n")))) (DoLet false false (PVar "via") (EBinOp "++" (EBinOp "++" (ELit (LString "   reached via: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "chain")))) (ELit (LString "\n")))) (DoExpr (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (EVar "header") (EVar "via")) (EApp (EVar "stringConcat") (EVar "lines"))))))))))) (arm (PTuple PWild (PCon "Err" (PVar "message"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EVar "message")) (ELit (LString "\n"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. no '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' entry found\n")))))))))
(DTypeSig false "takesAndReturnsString" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "takesAndReturnsString" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "mono"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" (PVar "arg") PWild (PVar "res")) () (EBinOp "&&" (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "arg"))) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "res"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isStringCon" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isStringCon" ((PCon "TCon" (PLit (LString "String")) PWild)) (EVar "True"))
(DFunDef false "isStringCon" ((PCon "TQual" (PVar "t") PWild)) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "t"))))
(DFunDef false "isStringCon" ((POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TFun" PWild PWild PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild))) (EVar "False"))
(DTypeSig false "listIsEmpty" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "listIsEmpty" ((PList)) (EVar "True"))
(DFunDef false "listIsEmpty" (PWild) (EVar "False"))
(DTypeSig false "paramToml" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramToml" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EVar "s"))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "pathSpelling") (EVar "s")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "programSpelling") (EVar "s")))) (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]")))) (arm (PCon "PProduct" (PVar "ax")) ((GBool (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "PProduct") (EVar "ax")))))) (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EApp (EVar "productTomlInline") (EVar "ax")))) (ELit (LString " }")))) (arm PWild () (ELit (LString "true")))))
(DTypeSig false "productTomlInline" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "productTomlInline" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "axisToToml")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))))
(DTypeSig false "axisToToml" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "String")))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "s")))) (ELit (LString ""))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PSet" (PCon "Some" (PVar "xs"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]"))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") PWild)) (EBinOp "++" (EVar "name") (ELit (LString " = true"))))
(DTypeSig false "quoteTok" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoteTok" ((PVar "s")) (EApp (EVar "escStr") (EVar "s")))
(DTypeSig true "manifestKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "manifestKey" ((PVar "atoms") (PVar "a")) (EIf (EApp (EApp (EVar "labelCollides") (EVar "atoms")) (EApp (EVar "atomLabel") (EVar "a"))) (EApp (EVar "qualifiedKey") (EVar "a")) (EApp (EVar "atomLabel") (EVar "a"))))
(DTypeSig false "labelCollides" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "labelCollides" ((PVar "atoms") (PVar "name")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "atomKey")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "b")) (EVar "name")))) (EVar "atoms"))))) (ELit (LInt 1))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "qualifiedKey" ((PVar "a")) (EApp (EVar "EP.qualifiedKey") (EVar "a")))
(DTypeSig true "unresolvedWhy" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "unresolvedWhy" ((PVar "a")) (EApp (EVar "EP.unresolvedWhy") (EVar "a")))
(DTypeSig false "joinTomlLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinTomlLines" ((PList)) (ELit (LString "")))
(DFunDef false "joinTomlLines" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinTomlLines") (EVar "xs")))) (ELit (LString ""))))
(DData Public "ManifestArgs" () ((variant "ManifestArgs" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))) ())
(DTypeSig true "runManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runManifest" ((PVar "analysis") (PVar "fnName")) (EApp (EApp (EVar "map") (EVar "frozenManifestToml")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))))
(DTypeSig false "hostManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CapabilityManifest")))))
(DFunDef false "hostManifest" ((PVar "analysis") (PVar "name")) (EBlock (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "r") "entry") "binding") (EVar "name")))) (EFieldAccess (EVar "outputs") "doManifestRequests"))) (DoLet false false (PVar "executed") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol")))) (EVar "named"))) (DoLet false false (PVar "selected") (EIf (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "executed")))) (EVar "executed") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol"))))) (EVar "named")))) (DoExpr (EMatch (EVar "selected") (arm (PList (PVar "request")) () (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EVar "outputs") "doManifestRequests")) (EFieldAccess (EVar "outputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EApp (EVar "Ok") (EVar "manifest"))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "missing checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'"))))))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' entry requested"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))))
(DTypeSig false "isExecuted" (TyFun (TyCon "InvocationProtocol") (TyCon "Bool")))
(DFunDef false "isExecuted" ((PCon "ExecutedMain")) (EVar "True"))
(DFunDef false "isExecuted" ((PCon "HostInvocation")) (EVar "False"))
(DTypeSig false "frozenManifestToml" (TyFun (TyCon "CapabilityManifest") (TyCon "String")))
(DFunDef false "frozenManifestToml" ((PVar "manifest")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EFieldAccess (EVar "manifest") "atoms"))) (DoExpr (EBinOp "++" (ELit (LString "[package.capabilities]\n")) (EApp (EVar "joinTomlLines") (EApp (EApp (EVar "map") (EApp (EVar "frozenAtomToml") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (EApp (EVar "keyedByModule") (EVar "manifest"))))) (EFieldAccess (EVar "manifest") "atoms")))))))
(DTypeSig false "frozenKey" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyCon "FrozenAtom") (TyCon "String")))))
(DFunDef false "frozenKey" ((PVar "labels") (PVar "apart") (PVar "a")) (EBlock (DoLet false false (PVar "shared") (EApp (EVar "snd") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (DoLet false false (PVar "key") (EIf (EBinOp "||" (EVar "shared") (EApp (EVar "apart") (EVar "a"))) (EApp (EVar "qualifiedLabel") (EVar "a")) (EFieldAccess (EVar "a") "label"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EFieldAccess (EVar "a") "label")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))))
(DTypeSig false "keyedByModule" (TyFun (TyCon "CapabilityManifest") (TyFun (TyCon "FrozenAtom") (TyCon "Bool"))))
(DFunDef false "keyedByModule" ((PVar "manifest") (PVar "a")) (EBinOp "&&" (EApp (EVar "isExecuted") (EFieldAccess (EFieldAccess (EVar "manifest") "request") "protocol")) (EApp (EVar "borrowsHostName") (EVar "a"))))
(DTypeSig false "borrowsHostName" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "borrowsHostName" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EApp (EVar "isGatedLabel") (EFieldAccess (EVar "a") "label"))) (arm PWild () (EVar "False"))))
(DData Public "GrantLine" () ((variant "GrantLine" (ConNamed (field "granted" (TyCon "FrozenAtom")) (field "key" (TyCon "String")) (field "line" (TyCon "String"))))) ())
(DTypeSig true "capabilityGrants" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "GrantLine"))))))
(DFunDef false "capabilityGrants" ((PVar "apart") (PVar "atoms") (PVar "wanted")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EVar "atoms"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (ELam ((PVar "a")) (EBinOp "||" (EApp (EVar "apart") (EVar "a")) (EApp (EVar "borrowsHostName") (EVar "a")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ERecordCreate "GrantLine" ((fa "granted" (EVar "a")) (fa "key" (EApp (EVar "key") (EVar "a"))) (fa "line" (EApp (EVar "fst") (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")))))))) (EVar "wanted")))))
(DTypeSig false "indexFrozenLabel" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "FrozenAtom") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "indexFrozenLabel" ((PVar "labels") (PVar "atom")) (EBlock (DoLet false false (PVar "origin") (EApp (EVar "frozenOrigin") (EFieldAccess (EVar "atom") "origin"))) (DoLet false false (PTuple (PVar "first") (PVar "collision")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "origin") (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "atom") "label")) (EVar "labels")))) (DoExpr (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "atom") "label")) (ETuple (EVar "first") (EBinOp "||" (EVar "collision") (EBinOp "/=" (EVar "first") (EVar "origin"))))) (EVar "labels")))))
(DTypeSig false "frozenOrigin" (TyFun (TyCon "TyConOrigin") (TyCon "String")))
(DFunDef false "frozenOrigin" ((PCon "OriginModule" (PVar "mid"))) (EBinOp "++" (ELit (LString "module:")) (EVar "mid")))
(DFunDef false "frozenOrigin" ((PCon "OriginBuiltin")) (ELit (LString "builtin")))
(DFunDef false "frozenOrigin" ((PCon "OriginUnresolved")) (ELit (LString "unresolved")))
(DTypeSig false "frozenAtomToml" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyCon "String"))))
(DFunDef false "frozenAtomToml" ((PVar "key") (PVar "a")) (EMatch (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")) (arm (PTuple (PVar "line") (PList)) () (EVar "line")) (arm (PTuple (PVar "line") (PVar "vars")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "  # unresolved: "))) (EApp (EVar "$core.display") (EApp (EVar "frozenVariablesWhy") (EVar "vars")))) (ELit (LString ""))))))
(DTypeSig false "frozenAtomGrant" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "FrozenVariable"))))))
(DFunDef false "frozenAtomGrant" ((PVar "key") (PVar "a")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "key") (EVar "a"))) (DoExpr (EMatch (EApp (EVar "frozenConsts") (EFieldAccess (EVar "a") "authority")) (arm (PCon "Some" (PVar "ps")) ((GBool (EApp (EApp (EVar "anyList") (EVar "pathClimbs")) (EVar "ps")))) (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EListLit))) (arm (PCon "Some" (PList (PVar "p"))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "paramToml") (EVar "p")))) (ELit (LString ""))) (EListLit))) (arm (PCon "Some" (PAs "ps" (PCons PWild (PCons PWild PWild)))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "paramToml")) (EVar "ps"))))) (ELit (LString "]"))) (EListLit))) (arm PWild () (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EApp (EVar "FV.values") (EApp (EApp (EVar "frozenVars") (EFieldAccess (EVar "a") "authority")) (EVar "Map.empty")))))))))
(DTypeSig false "frozenConsts" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "frozenConsts" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "Some") (EListLit (EVar "p"))))
(DFunDef false "frozenConsts" ((PCon "FrozenJoin" (PVar "members"))) (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (EVar "identity"))) (EApp (EVar "frozenConstantMembers") (EVar "members"))))
(DFunDef false "frozenConsts" (PWild) (EVar "None"))
(DTypeSig false "frozenConstantMembers" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAuthority")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "frozenConstantMembers" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "frozenConstantMembers" ((PCons (PVar "member") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConsts") (EVar "member"))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConstantMembers") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Some") (EBinOp "::" (EVar "ps") (EVar "more"))))))))
(DTypeSig false "frozenVarName" (TyFun (TyCon "FrozenVariable") (TyCon "String")))
(DFunDef false "frozenVarName" ((PVar "v")) (EApp (EApp (EVar "optionOr") (EBinOp "++" (ELit (LString "k")) (EApp (EVar "intToString") (EFieldAccess (EVar "v") "localId")))) (EFieldAccess (EVar "v") "sourceName")))
(DTypeSig false "frozenVars" (TyFun (TyCon "FrozenAuthority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")))))
(DFunDef false "frozenVars" ((PCon "FrozenVar" (PVar "v")) (PVar "vars")) (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "v") "localId")) (EVar "v")) (EVar "vars")))
(DFunDef false "frozenVars" ((PCon "FrozenJoin" (PVar "members")) (PVar "vars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EVar "a")) (EVar "acc")))) (EVar "vars")) (EVar "members")))
(DFunDef false "frozenVars" ((PCon "FrozenProduct" (PVar "axes")) (PVar "vars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EApp (EVar "snd") (EVar "a"))) (EVar "acc")))) (EVar "vars")) (EVar "axes")))
(DFunDef false "frozenVars" ((PCon "FrozenConst" PWild) (PVar "vars")) (EVar "vars"))
(DTypeSig false "frozenVariablesWhy" (TyFun (TyApp (TyCon "List") (TyCon "FrozenVariable")) (TyCon "String")))
(DFunDef false "frozenVariablesWhy" ((PVar "vars")) (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "frozenVarName") (EVar "v"))) (ELit (LString "`"))))) (EVar "vars")) (arm (PList (PVar "one")) () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variable ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (arm (PVar "names") () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variables ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))
(DTypeSig true "frozenAtomText" (TyFun (TyCon "FrozenAtom") (TyCon "String")))
(DFunDef false "frozenAtomText" ((PVar "atom")) (EMatch (EFieldAccess (EVar "atom") "authority") (arm (PCon "FrozenJoin" (PList)) () (EBinOp "++" (EFieldAccess (EVar "atom") "label") (ELit (LString " {}")))) (arm (PCon "FrozenJoin" (PVar "members")) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EFieldAccess (EVar "atom") "label") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (arm (PVar "authority") () (EBinOp "++" (EFieldAccess (EVar "atom") "label") (EApp (EVar "frozenAuthorityText") (EVar "authority"))))))
(DTypeSig false "frozenAuthorityText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "drender") (EVar "p")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenVar" (PVar "v"))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "frozenVarName") (EVar "v"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PList))) (ELit (LString " {}")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenProduct" (PVar "axes"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "frozenAxisText") (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PCon "FrozenConst" (PVar "p")) () (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "p")))) (arm PWild () (EVar "True"))))) (EVar "axes"))))))
(DTypeSig false "frozenAxisText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAxisText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "renderAxisVal") (EVar "p")))
(DFunDef false "frozenAxisText" ((PCon "FrozenVar" (PVar "v"))) (EApp (EVar "frozenVarName") (EVar "v")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PList))) (ELit (LString "{}")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (EVar "frozenAxisText")) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAxisText" ((PVar "authority")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "authority")))) (ELit (LString ")"))))
(DTypeSig true "manifestToAllowStr" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "manifestToAllowStr" ((PVar "atoms")) (EBlock (DoLet false false (PVar "toks") (EApp (EApp (EVar "flatMap") (EVar "atomToAllowToks")) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "toks")))))
(DTypeSig false "atomToAllowToks" (TyFun (TyCon "Atom") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomToAllowToks" ((PVar "a")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "atomLabel") (EVar "a"))) (DoExpr (EMatch (EApp (EVar "authConsts") (EApp (EVar "atomAuth") (EVar "a"))) (arm (PCon "Some" (PVar "ps")) ((GBool (EApp (EApp (EVar "anyList") (EVar "pathClimbs")) (EVar "ps")))) (EListLit (EVar "label"))) (arm (PCon "Some" (PAs "ps" (PCons PWild PWild))) () (EApp (EApp (EVar "map") (EApp (EVar "paramAllowTok") (EVar "label"))) (EVar "ps"))) (arm PWild () (EListLit (EVar "label")))))))
(DTypeSig false "paramAllowTok" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "String"))))
(DFunDef false "paramAllowTok" ((PVar "label") (PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "pathSpelling") (EVar "s")))) (ELit (LString "")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "programSpelling") (EVar "s")))) (ELit (LString "")))) (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "={"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "xs")))) (ELit (LString "}")))) (arm (PCon "PProduct" (PVar "ax")) ((GBool (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "PProduct") (EVar "ax")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "productAllowRhs") (EVar "ax")))) (ELit (LString "")))) (arm PWild () (EVar "label"))))
(DTypeSig false "productAllowRhs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "productAllowRhs" ((PVar "ax")) (EApp (EVar "joinSemiTok") (EApp (EApp (EVar "flatMap") (EVar "axisToAllow")) (EVar "ax"))))
(DTypeSig false "axisToAllow" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "axisToAllow" ((PTuple (PVar "name") (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "=\""))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\"")))))
(DFunDef false "axisToAllow" ((PTuple (PVar "name") (PCon "PSet" (PCon "Some" (PVar "xs"))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "={"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "xs")))) (ELit (LString "}")))))
(DFunDef false "axisToAllow" (PWild) (EListLit))
(DTypeSig false "joinSemiTok" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSemiTok" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EVar "xs")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "ManifestRequest" true) (mem "ManifestLookup" true) (mem "InvocationProtocol" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "FrozenVariable" false) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "manifestAllowedBy" false) (mem "permitAmong" false) (mem "qualifiedLabel" false))))
(DUse false (UseAlias ("map") "FV"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "target_profile") ((mem "isGatedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "renderAxisVal" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "moduleNameOf" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false "hasText") (mem "lines" false) (mem "stripPrefix" false) (mem "trimAscii" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "AxisGrants" false) (mem "Grant" true) (mem "RunPolicy" true) (mem "decidingEntries" false) (mem "grantEntries" false) (mem "policyKey" false) (mem "qualifiedKeys" false) (mem "readGrantLines" false) (mem "readPolicy" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "canonParam" false) (mem "drender" false) (mem "isSubTop" false) (mem "Param" true) (mem "pathClimbs" false) (mem "pathSpelling" false) (mem "programSpelling" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authConsts" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false) (mem "dtopIn" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "externLabels" false))))
(DUse false (UseAlias ("types" "effect_policy") "EP"))
(DUse false (UseGroup ("types" "effect_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "buildCallGraph" false) (mem "fnEffectsTable" false) (mem "refusedLike" false) (mem "topNames" false) (mem "viaChain" false) (mem "allOk" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomKey" false) (mem "atomLabel" false) (mem "atomAuth" false) (mem "labelKey" false) (mem "Atom" true) (mem "EffLabel" true))))
(DUse false (UseGroup ("ir" "dce") ((mem "ReachRoots" true) (mem "declaresBuiltins" false) (mem "reachedExternRoutes" false) (mem "runtimeUnit" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "effParamSurface" false) (mem "Decl" true) (mem "Expr" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "shouldAutoPrintMain" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "ScopedUnit" true) (mem "mangleCtorCollisionsPair" false) (mem "scopeUnitNames" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "moduleSchemes" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ElabResult" false) (mem "DriveInputs" true) (mem "DriveOutputs" true) (mem "StepKeys" false) (mem "DeclEnvModule" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolvedRuntime" false) (mem "resolvedCore" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesWithReport" false) (mem "elaborateModulesKeyed" false) (mem "entrySplit" false) (mem "pubSchemes" false) (mem "bindingGrantArity" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalModulesRootEnvFacts" false) (mem "buildStampExterns" false) (mem "externBindings" false) (mem "apply" false) (mem "readOutput" false) (mem "resetOutput" false) (mem "ppValue" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "escStr" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "listLen" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "isNonEmptyL" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "mapWithIndex" false) (mem "partition" false) (mem "replicate" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DData Public "PolicyArgs" () ((variant "PolicyArgs" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "splitComma" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitComma" ((PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "s")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "start") (PVar "i") (PVar "open")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "n"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "open")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "{"))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (ELit (LChar "{")) (EVar "open"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "["))) (EApp (EApp (EApp (EVar "opensValue") (EVar "cs")) (EVar "start")) (EVar "i"))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (ELit (LChar "[")) (EVar "open"))) (EIf (EApp (EApp (EVar "closes") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EVar "open")) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "open"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ","))) (EApp (EVar "listIsEmpty") (EVar "open"))) (EBinOp "::" (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "i")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "closes" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "closes" ((PLit (LChar "}")) (PCons (PLit (LChar "{")) PWild)) (EVar "True"))
(DFunDef false "closes" ((PLit (LChar "]")) (PCons (PLit (LChar "[")) PWild)) (EVar "True"))
(DFunDef false "closes" (PWild PWild) (EVar "False"))
(DTypeSig false "opensValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "opensValue" ((PVar "cs") (PVar "start") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "start")) (EVar "False") (EIf (EApp (EVar "isBlank") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "="))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EBinOp "-" (EVar "i0") (ELit (LInt 1))))))
(DTypeSig false "isBlank" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBlank" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))))
(DTypeSig false "unpadded" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unpadded" ((PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "s")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "from" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isBlank") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "from") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "upTo" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "j") (ELit (LInt 0))) (EApp (EVar "isBlank") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "cs")))) (EApp (EVar "upTo") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EApp (EVar "from") (ELit (LInt 0)))) (EApp (EVar "upTo") (EVar "n")))))
(DTypeSig false "sliceStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "sliceStr" ((PVar "cs") (PVar "a") (PVar "b")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "sliceGo") (EVar "cs")) (EVar "a")) (EVar "b")))))
(DTypeSig false "sliceGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "sliceGo" ((PVar "cs") (PVar "a0") (PVar "b")) (ELetGroup ((lgb "go" (clause ((PVar "a")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "a")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "a") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "a0"))))
(DTypeSig false "parsePolicy" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "parsePolicy" ((PVar "s")) (EIf (EApp (EApp (EDictApp "any") (EVar "opensTable")) (EApp (EVar "lines") (EVar "s"))) (EMatch (EApp (EApp (EVar "readPolicy") (ELit (LString ""))) (EVar "s")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the `--allow` text opens a table, so it is read whole as a policy file")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EVar "Ok") (ERecordUpdate (EVar "policy") ((fa "file" (ELit (LString "--allow")))))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allOk") (EApp (EApp (EMethodRef "map") (EVar "parsePolicyTok")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "tok")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "tok")) (ELit (LString ""))))) (EApp (EVar "splitComma") (EVar "s")))))) (ELam ((PVar "entries")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "joinedGrants") (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "entries")))) (ELam ((PVar "grants")) (EApp (EVar "Ok") (ERecordCreate "RunPolicy" ((fa "file" (ELit (LString "--allow"))) (fa "grants" (EVar "grants")) (fa "declared" (EListLit))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parsePolicyTok" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))))))
(DFunDef false "parsePolicyTok" ((PVar "spelled")) (EBlock (DoLet false false (PVar "tok") (EApp (EVar "trimAscii") (EVar "spelled"))) (DoLet false false (PVar "read") (EIf (EApp (EApp (EVar "hasText") (ELit (LString "\n"))) (EVar "tok")) (EApp (EVar "grantLines") (EVar "tok")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "unmarked") (EVar "True")) (EVar "tok"))) (ELam (PWild) (EApp (EVar "entryLine") (EVar "tok"))))) (EVar "grantLines")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "optionOr") (EVar "why")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "line 1: "))) (EVar "why"))))) (arm (PVar "grants") () (EVar "grants"))))) (DoExpr (EMatch (EVar "read") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "policy entry '")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PVar "grants") () (EVar "grants"))))))
(DTypeSig false "entryLine" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "entryLine" ((PVar "tok")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "tok"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "splitOnFirstEq") (EVar "cs")) (EVar "n")) (ELit (LInt 0))) (arm (PCon "None") ((GBool (EApp (EVar "isQuoted") (EVar "tok")))) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString " = true"))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = true"))))) (EApp (EVar "keyText") (EVar "tok")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "isQuoted") (EVar "tok")))) (EApp (EVar "Ok") (EVar "tok"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "keyText") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (ELit (LInt 0))) (EVar "i"))))) (ELam ((PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "valueText") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))))) (ELam ((PVar "value")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))))))))))))
(DTypeSig false "keyText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "keyText" ((PVar "key")) (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "no label stands before the `=`"))) (EIf (EApp (EVar "isNamed") (EVar "key")) (EApp (EVar "Ok") (EApp (EVar "tomlQuoted") (EVar "key"))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is no label; write `L`, `L=value` or `module.L=value`, or the whole entry as a manifest prints it, its key in double quotes")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "labelChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "labelChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
(DTypeSig false "isNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNamed" ((PVar "text")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "inName") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EBinOp "&&" (EVar "inName") (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "labelChar") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "/=" (EVar "c") (ELit (LChar ".")))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "False")) (EApp (EVar "chars") (EVar "text")))))
(DTypeSig false "valueText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "valueText" ((PVar "rhs")) (EIf (EBinOp "||" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "rhs")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EVar "rhs"))) (EApp (EVar "Ok") (EVar "rhs")) (EIf (EBinOp "&&" (EApp (EVar "isBraced") (EVar "rhs")) (EApp (EVar "rhsIsProduct") (EVar "rhs"))) (EApp (EVar "Ok") (EVar "rhs")) (EIf (EApp (EVar "isBraced") (EVar "rhs")) (EApp (EVar "membersText") (EVar "rhs")) (EIf (EApp (EVar "rhsIsProduct") (EVar "rhs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "axes")) (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "axes")))) (ELit (LString " }"))))) (EApp (EVar "allOk") (EApp (EApp (EMethodRef "map") (EVar "axisText")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "part")) (EBinOp "/=" (EApp (EVar "unpadded") (EVar "part")) (ELit (LString ""))))) (EApp (EVar "splitSemi") (EVar "rhs")))))) (EIf (EVar "otherwise") (EApp (EVar "bareText") (EVar "rhs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "bareText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "bareText" ((PVar "text")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))))) (EApp (EVar "chars") (EVar "text"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "` is no value: a quote or a brace in it is not closed; write the value in double quotes if it holds one")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EVar "tomlQuoted") (EVar "text"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isBraced" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBraced" ((PVar "rhs")) (EBinOp "&&" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "{"))) (EVar "rhs")) (EApp (EApp (EVar "stringEndsWith") (ELit (LString "}"))) (EVar "rhs"))))
(DTypeSig false "membersText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "membersText" ((PVar "braced")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "braced")) (ELit (LInt 1)))) (EVar "braced"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "unpadded") (EVar "inner")) (ELit (LString ""))) (EApp (EVar "Ok") (ELit (LString "[]"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "members")) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "members")))) (ELit (LString "]"))))) (EApp (EVar "allOk") (EApp (EApp (EMethodRef "map") (ELam ((PVar "written")) (EApp (EApp (EVar "memberText") (EVar "braced")) (EApp (EVar "unpadded") (EVar "written"))))) (EApp (EApp (EVar "splitAt") (ELit (LChar ","))) (EVar "inner")))))))))
(DTypeSig false "memberText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "memberText" ((PVar "braced") (PVar "written")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "written")) (EApp (EVar "Ok") (EVar "written")) (EIf (EBinOp "==" (EVar "written") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "braced"))) (ELit (LString "` has an empty member; write `\"\"` for the empty string")))) (EIf (EVar "otherwise") (EApp (EVar "bareText") (EVar "written")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "axisText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "axisText" ((PVar "spec")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "spec"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "splitOnFirstEq") (EVar "cs")) (EVar "n")) (ELit (LInt 0))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis '")) (EApp (EVar "$core.display") (EApp (EVar "unpadded") (EVar "spec")))) (ELit (LString "' has no value; write `"))) (EApp (EVar "$core.display") (EApp (EVar "unpadded") (EVar "spec")))) (ELit (LString "=…`, or leave the axis out for its whole domain"))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "axis") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (ELit (LInt 0))) (EVar "i")))) (DoLet false false (PVar "value") (EApp (EVar "unpadded") (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "axis") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isNamed") (EVar "axis")))) (EApp (EApp (EVar "hasText") (ELit (LString "."))) (EVar "axis"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "` is no axis name")))) (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis '")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "' has no value; write `"))) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "=…`, or leave the axis out for its whole domain")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "axis")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (EApp (EVar "axisValueText") (EVar "value"))))))))))))
(DTypeSig false "axisValueText" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "axisValueText" ((PVar "value")) (EIf (EBinOp "||" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "value")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EVar "value"))) (EApp (EVar "Ok") (EVar "value")) (EIf (EApp (EVar "isBraced") (EVar "value")) (EApp (EVar "membersText") (EVar "value")) (EIf (EVar "otherwise") (EApp (EVar "bareText") (EVar "value")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "joinedGrants" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))))))
(DFunDef false "joinedGrants" ((PVar "entries")) (EBlock (DoLet false true (PVar "add") (ELam ((PTuple (PVar "order") (PVar "byKey"))) (ELam ((PTuple (PVar "key") (PVar "grant"))) (EMatch (EApp (EApp (EVar "FV.get") (EVar "key")) (EVar "byKey")) (arm (PCon "None") () (ETuple (EBinOp "::" (EVar "key") (EVar "order")) (EApp (EApp (EApp (EVar "FV.insert") (EVar "key")) (EListLit (EVar "grant"))) (EVar "byKey")))) (arm (PCon "Some" (PVar "later")) () (ETuple (EVar "order") (EApp (EApp (EApp (EVar "FV.insert") (EVar "key")) (EBinOp "::" (EVar "grant") (EVar "later"))) (EVar "byKey")))))))) (DoLet false false (PTuple (PVar "order") (PVar "byKey")) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (ETuple (EListLit) (EVar "FV.empty"))) (EVar "entries"))) (DoLet false true (PVar "joined") (ELam ((PVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "grant")) (ETuple (EVar "key") (EVar "grant")))) (EApp (EApp (EVar "joinGrants") (EVar "key")) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "FV.get") (EVar "key")) (EVar "byKey")))))))) (DoExpr (EApp (EVar "allOk") (EApp (EApp (EMethodRef "map") (EVar "joined")) (EApp (EVar "reverse") (EVar "order")))))))
(DTypeSig false "joinGrants" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "joinGrants" (PWild (PList (PVar "only"))) (EApp (EVar "Ok") (EVar "only")))
(DFunDef false "joinGrants" ((PVar "key") (PVar "grants")) (EIf (EApp (EApp (EDictApp "any") (EVar "isWhole")) (EVar "grants")) (EApp (EVar "Ok") (EVar "Whole")) (EIf (EVar "otherwise") (EMatch (ETuple (EApp (EApp (EMethodRef "traverse") (EVar "elementsOf")) (EVar "grants")) (EApp (EApp (EMethodRef "traverse") (EVar "tablesOf")) (EVar "grants"))) (arm (PTuple (PCon "Some" (PVar "elements")) PWild) () (EApp (EVar "Ok") (EApp (EVar "Elements") (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "elements"))))) (arm (PTuple PWild (PCon "Some" (PVar "tables"))) () (EApp (EVar "Ok") (EApp (EVar "Tables") (EApp (EVar "FV.fromList") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "axes")) (ETuple (EApp (EVar "intToString") (EVar "i")) (EVar "axes")))) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "tables"))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is granted both values and tables of axes; write each value as a table of its axis, `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = [{ Axis = \"value\" }, { … }]`")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isWhole" (TyFun (TyCon "Grant") (TyCon "Bool")))
(DFunDef false "isWhole" ((PCon "Whole")) (EVar "True"))
(DFunDef false "isWhole" (PWild) (EVar "False"))
(DTypeSig false "elementsOf" (TyFun (TyCon "Grant") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "elementsOf" ((PCon "Elements" (PVar "elements"))) (EApp (EVar "Some") (EVar "elements")))
(DFunDef false "elementsOf" (PWild) (EVar "None"))
(DTypeSig false "tablesOf" (TyFun (TyCon "Grant") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "AxisGrants")))))
(DFunDef false "tablesOf" ((PCon "Axes" (PVar "axes"))) (EApp (EVar "Some") (EListLit (EVar "axes"))))
(DFunDef false "tablesOf" ((PCon "Tables" (PVar "tables"))) (EApp (EVar "Some") (EApp (EVar "FV.values") (EVar "tables"))))
(DFunDef false "tablesOf" (PWild) (EVar "None"))
(DTypeSig false "isQuoted" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isQuoted" ((PVar "key")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "\""))) (EVar "key")))
(DTypeSig false "grantLines" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant"))))))
(DFunDef false "grantLines" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allOk") (EApp (EApp (EMethodRef "map") (EVar "readableLine")) (EApp (EVar "lines") (EVar "text"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readGrantLines") (EVar "text"))) (ELam ((PVar "policy")) (EApp (EVar "Ok") (EFieldAccess (EVar "policy") "grants")))))))
(DTypeSig false "opensTable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensTable" ((PVar "line")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EApp (EVar "trimAscii") (EVar "line"))))
(DTypeSig false "readableLine" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "readableLine" ((PVar "line")) (EIf (EApp (EVar "opensTable") (EVar "line")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EVar "line")))) (ELit (LString "` opens a table, which is read where the whole `--allow` text is a policy file: there a line begins with it, and here a comma stands before it")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "unmarked") (EVar "False")) (EVar "line")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unmarked" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "unmarked" ((PVar "primes") (PVar "text")) (EMatch (EApp (EApp (EVar "markOutsideQuotes") (EVar "primes")) (EApp (EVar "stringToChars") (EVar "text"))) (arm (PCon "Some" (PLit (LChar "#"))) () (EApp (EVar "Err") (ELit (LString "a `#` comment is not read in `--allow`; take it out, or put the `#` in double quotes if it is part of a key or a value")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "a single-quoted key or string is not read in `--allow`; write it in double quotes")))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "splitAt" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitAt" ((PVar "sep") (PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "s")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "start") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "n"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EVar "start")) (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "sep")) (EBinOp "::" (EApp (EApp (EApp (EVar "sliceStr") (EVar "cs")) (EVar "start")) (EVar "i")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "splitSemi" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitSemi" () (EApp (EVar "splitAt") (ELit (LChar ";"))))
(DTypeSig false "rhsIsProduct" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "rhsIsProduct" ((PVar "rhs")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "splitOnFirstEq") (EApp (EVar "stringToChars") (EVar "rhs"))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (EVar "rhs")))) (ELit (LInt 0)))))
(DTypeSig false "afterQuote" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "afterQuote" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "markOutsideQuotes" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "Option") (TyCon "Char")))))
(DFunDef false "markOutsideQuotes" ((PVar "primes") (PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "primed" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EVar "primes") (EBinOp ">" (EVar "i") (ELit (LInt 0)))) (EApp (EVar "primeBase") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "#"))) (EApp (EVar "Some") (ELit (LChar "#"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "'"))) (EApp (EVar "not") (EApp (EVar "primed") (EVar "i")))) (EApp (EVar "Some") (ELit (LChar "'"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "primeBase" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "primeBase" ((PVar "c")) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LChar "."))) (EApp (EVar "labelChar") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))))
(DTypeSig false "splitOnFirstEq" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "splitOnFirstEq" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "afterQuote") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "="))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "grantLabels" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "grantLabels" ((PVar "domainOf") (PVar "policy")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "grant"))) (EApp (EApp (EApp (EVar "grantTexts") (EApp (EApp (EVar "optionOr") (EVar "PUnit")) (EApp (EVar "domainOf") (EVar "key")))) (EVar "key")) (EVar "grant")))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig false "grantTexts" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantTexts" ((PVar "domain") (PVar "key") (PVar "grant")) (EBlock (DoLet false false (PVar "shown") (EApp (EVar "shownKey") (EVar "key"))) (DoExpr (EMatch (EVar "grant") (arm (PCon "Whole") () (EListLit (EVar "shown"))) (arm (PCon "Elements" (PList)) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " {}"))))) (arm (PCon "Elements" (PVar "elements")) () (EApp (EVar "policyLabels") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (ETuple (EVar "shown") (EVar "entry")))) (EApp (EApp (EVar "grantEntries") (EVar "domain")) (EApp (EVar "Elements") (EVar "elements")))))) (arm (PCon "Axes" (PVar "axes")) () (EListLit (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (arm (PCon "Tables" (PVar "tables")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "axes")) (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (EApp (EVar "FV.values") (EVar "tables"))))))))
(DTypeSig false "shownKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownKey" ((PVar "key")) (EIf (EApp (EVar "isNamed") (EVar "key")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))
(DTypeSig false "tableText" (TyFun (TyCon "Param") (TyFun (TyCon "AxisGrants") (TyCon "String"))))
(DFunDef false "tableText" ((PVar "domain") (PVar "axes")) (EBlock (DoLet false false (PVar "schema") (EMatch (EVar "domain") (arm (PCon "PProduct" (PVar "declared")) () (EVar "declared")) (arm PWild () (EListLit)))) (DoLet false true (PVar "shown") (ELam ((PTuple (PVar "axis") (PVar "elements"))) (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EVar "EPTop"))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) (PCon "Some" (PCon "PSet" PWild))) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EListLit (EVar "one"))))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPLit") (EVar "one")))) (arm (PTuple (PCon "Some" (PVar "several")) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EVar "several"))))))) (DoExpr (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (EVar "shown")) (EVar "axes")))))))
(DTypeSig true "policyLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "policyLabels" ((PList)) (EListLit))
(DFunDef false "policyLabels" ((PCons (PTuple (PVar "l") (PVar "p")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EVar "l") (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EVar "p"))) (EApp (EVar "policyLabels") (EVar "rest"))))
(DTypeSig false "stubSource" (TyCon "String"))
(DFunDef false "stubSource" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "cacheGet req = \"\"\n")) (ELit (LString "cacheSet req result = ()\n")) (ELit (LString "logEvent s = putStr (stringConcat [\"   [LOG] \", s, \"\\n\"])\n")) (ELit (LString "getEnv k = None\n")) (ELit (LString "args u = []\n")) (ELit (LString "executablePath u = \"\"\n")) (ELit (LString "currentDir u = Err \"\"\n")) (ELit (LString "environment u = []\n")) (ELit (LString "processIdRaw u = 1\n")) (ELit (LString "hostNameRaw u = \"localhost\"\n")) (ELit (LString "cpuCountRaw u = 1\n")) (ELit (LString "readFile p g = Err \"\"\n")) (ELit (LString "readFileBytes p g = Err \"\"\n")) (ELit (LString "fileExists p g = False\n")) (ELit (LString "canonicalizePath p g = Err \"\"\n")) (ELit (LString "listDir p g = Err \"\"\n")) (ELit (LString "statFile p g = Err \"\"\n")) (ELit (LString "writeFile p c g = Err \"\"\n")) (ELit (LString "writeFileBytes p b g = Err \"\"\n")) (ELit (LString "appendFile p c g = Err \"\"\n")) (ELit (LString "makeDir p g = Err \"\"\n")) (ELit (LString "removeFile p g = Err \"\"\n")) (ELit (LString "rename o n gs gd = Err \"\"\n")) (ELit (LString "removeDir p g = Err \"\"\n")) (ELit (LString "runCommand cmd a g = Err \"\"\n")) (ELit (LString "runCommandBatch cmd j a g = []\n")) (ELit (LString "netResolve h g = Err \"\"\n")) (ELit (LString "netTcpConnect h p g = Err \"\"\n")) (ELit (LString "netTcpListen h p g = Err \"\"\n")) (ELit (LString "netListenPort fd = Err \"\"\n")) (ELit (LString "netTcpAccept fd = Err \"\"\n")) (ELit (LString "netSend fd b = Err \"\"\n")) (ELit (LString "netRecv fd n = Err \"\"\n")) (ELit (LString "netShutdown fd how = Err \"\"\n")) (ELit (LString "netClose fd = Err \"\"\n")) (ELit (LString "netSetTimeout fd ms = Err \"\"\n")))))
(DTypeSig false "sampleRequest" (TyCon "String"))
(DFunDef false "sampleRequest" () (ELit (LString "X-Forwarded-For: 192.168.1.1")))
(DTypeSig false "runPlugin" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ElabResult") (TyCon "String")))))
(DFunDef false "runPlugin" ((PVar "fnName") (PVar "grants") (PVar "elab")) (EBlock (DoLet false false (PVar "stubD") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PTuple (PVar "coreE") (PVar "modulesE")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "facts")) (EApp (EVar "buildStampExterns") (ELit LUnit))) (EBinOp "++" (EVar "coreE") (EVar "stubD"))) (EVar "modulesE"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupValue") (EVar "fnName")) (EVar "rootEnv")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "   (no '")) (EVar "fnName")) (ELit (LString "' binding in output)\n")))) (arm (PCon "Some" (PVar "fnVal")) () (EBlock (DoLet false false (PVar "granted") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "f") PWild) (EApp (EApp (EVar "apply") (EVar "f")) (EApp (EVar "VList") (EListLit))))) (EVar "fnVal")) (EApp (EApp (EVar "replicate") (EVar "grants")) (ELit LUnit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "apply") (EVar "granted")) (EApp (EVar "VString") (EVar "sampleRequest")))) (DoLet false false (PVar "logged") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "logged"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "result")))) (ELit (LString "\n"))))))))))
(DTypeSig false "unprovidedExterns" (TyFun (TyCon "String") (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unprovidedExterns" ((PVar "fnName") (PVar "target")) (EBlock (DoLet false false (PVar "stubs") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PVar "provided") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "externBindings") (ELit LUnit))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "buildStampExterns") (ELit LUnit)))) (EApp (EApp (EMethodRef "filterMap") (EVar "definedName")) (EVar "stubs")))) (EVar "omEmpty"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "StartupRoots")) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "target") "tiRuntime")))) (EFieldAccess (EVar "target") "tiCore")) (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EFieldAccess (EVar "target") "tiModules")))) (DoLet false true (PVar "stubbed") (ELam ((PTuple (PVar "mid") (PVar "n"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "provided")) (EBinOp "||" (EApp (EVar "declaresBuiltins") (EVar "mid")) (EApp (EVar "isNone") (EApp (EVar "runtimeAbi") (EVar "n"))))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EApp (EVar "not") (EApp (EVar "stubbed") (EVar "key"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "routes"))))))))
(DTypeSig false "definedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "definedName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "definedName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definedName") (EVar "d")))
(DFunDef false "definedName" (PWild) (EVar "None"))
(DTypeSig false "startingAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "startingAt" ((PLit (LString "main")) (PVar "modules")) (EVar "modules"))
(DFunDef false "startingAt" (PWild (PList)) (EListLit))
(DFunDef false "startingAt" ((PVar "fnName") (PList (PTuple (PVar "mid") (PVar "decls")))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "EVar") (EVar "fnName"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (DoExpr (EListLit (ETuple (EVar "mid") (EBinOp "::" (EVar "start") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "/=" (EApp (EVar "definedName") (EVar "d")) (EApp (EVar "Some") (ELit (LString "main")))))) (EVar "decls"))))))))
(DFunDef false "startingAt" ((PVar "fnName") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EVar "rest"))))
(DTypeSig false "noSampleRun" (TyFun (TyCon "String") (TyCon "Sample")))
(DFunDef false "noSampleRun" ((PVar "why")) (EApp (EVar "NoSample") (EBinOp "++" (EBinOp "++" (ELit (LString "   no sample run: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n")))))
(DTypeSig false "lookupValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupValue" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupValue" ((PVar "k") (PCons (PTuple (PVar "n") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupValue") (EVar "k")) (EVar "rest"))))
(DData Public "TargetInputs" () ((variant "TargetInputs" (ConNamed (field "tiSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "tiEntryDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiAutoPrintCall" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "tiCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "tiRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiOutputs" (TyCon "DriveOutputs")) (field "tiEffectModules" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tiStdlibOwned" (TyApp (TyCon "List") (TyCon "String"))) (field "tiModuleSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))) ())
(DTypeSig true "effectModules" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "effectModules" ((PVar "modules")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (EApp (EVar "moduleNameOf") (EVar "mid"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "declaredEffects") (EVar "decls"))))) (EVar "modules")))) (EVar "omEmpty")))
(DTypeSig true "declaredEffects" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredEffects" () (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))))
(DTypeSig true "namedOutputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "namedOutputs" ((PVar "names") (PVar "modules") (PVar "outputs")) (EBlock (DoLet false true (PVar "namedAtom") (ELam ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "origin" (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EFieldAccess (EVar "a") "origin"))))))) (DoLet false false (PVar "namedDomains") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "label")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "domain")) (ETuple (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EVar "domain")))) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EFieldAccess (EVar "outputs") "doEffectDomains"))))) (EApp (EVar "declaredEffects") (EVar "decls"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")) (EApp (EVar "Some") (EVar "mid"))))) (EVar "modules")))) (DoExpr (ERecordUpdate (EVar "outputs") ((fa "doManifests" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ERecordUpdate (EVar "m") ((fa "atoms" (EApp (EApp (EMethodRef "map") (EVar "namedAtom")) (EFieldAccess (EVar "m") "atoms"))))))) (EFieldAccess (EVar "outputs") "doManifests"))) (fa "doEffectDomains" (EBinOp "++" (EVar "namedDomains") (EFieldAccess (EVar "outputs") "doEffectDomains"))))))))
(DTypeSig false "namedOrigin" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))
(DFunDef false "namedOrigin" ((PVar "names") (PCon "OriginModule" (PVar "mid"))) (EApp (EVar "OriginModule") (EApp (EApp (EVar "optionOr") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")))))
(DFunDef false "namedOrigin" (PWild (PVar "origin")) (EVar "origin"))
(DTypeSig false "namedLabel" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Atom") (TyCon "Atom"))))
(DFunDef false "namedLabel" ((PVar "names") (PCon "Atom" (PCon "EffLabel" (PVar "label") (PVar "origin")) (PVar "authority"))) (EApp (EApp (EVar "Atom") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EVar "origin")))) (EVar "authority")))
(DTypeSig true "effectRoute" (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "effectRoute" ((PVar "analysis") (PVar "start") (PVar "wanted")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "fst")) (EApp (EVar "last") (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false false (PTuple PWild (PVar "units")) (EApp (EApp (EApp (EVar "scopeUnitNames") (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoLet false false (PTuple (PVar "builtins") (PVar "modules")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EFieldAccess (EVar "u") "unitId") (EVar "runtimeUnit")))) (EVar "units"))) (DoLet false false (PVar "primitives") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "primitiveAtoms") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains"))) (EVar "builtins"))) (DoLet false false (PVar "steps") (EApp (EApp (EDictApp "flatMap") (EVar "unitSteps")) (EVar "modules"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EVar "key") (EVar "step")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "keyOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EApp (EVar "stepText") (EVar "step")) (EVar "key")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "u") "unitId")) (EFieldAccess (EVar "analysis") "tiStdlibOwned"))))) (EVar "modules"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "buildCallGraph") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "primitives")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "steps")))) (EVar "omEmpty"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "map") (EFieldAccess (EVar "u") "scopeDecl")) (EFieldAccess (EVar "u") "unitDecls")))) (EVar "own")))) (DoLet false false (PVar "table") (EApp (EVar "fnEffectsTable") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "schemes"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "scheme")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "mid") (EVar "name")))) (EVar "keyOf"))))) (EVar "schemes")))) (EFieldAccess (EVar "analysis") "tiModuleSchemes")))) (DoLet false false (PVar "performs") (EApp (EApp (EVar "omFromPairs") (EVar "primitives")) (EVar "table"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "entry") (EVar "start")))) (EVar "keyOf")) (arm (PCon "None") () (EListLit (ETuple (EVar "entry") (EVar "start")))) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "named")))) (EApp (EApp (EApp (EApp (EApp (EVar "viaChain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "primitives"))) (EVar "omEmpty"))) (EVar "graph")) (EVar "performs")) (EVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp ">>" (EApp (EVar "namedLabel") (EFieldAccess (EVar "analysis") "tiEffectModules")) (EVar "$sec$s")))) (EVar "wanted")))))))))
(DTypeSig false "primitiveAtoms" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "primitiveAtoms" ((PVar "domains") (PVar "unit")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "labels"))) (ETuple (EVar "name") (EApp (EApp (EMethodRef "map") (EApp (EVar "atomOfLabel") (EVar "domains"))) (EVar "labels"))))) (EApp (EVar "externLabels") (EApp (EApp (EMethodRef "map") (EFieldAccess (EVar "unit") "scopeDecl")) (EFieldAccess (EVar "unit") "unitDecls")))))
(DTypeSig false "unitSteps" (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "unitSteps" ((PVar "u")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "zipL") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "u") "unitId") (EVar "n")))) (EApp (EVar "topNames") (EVar "d")))) (EApp (EVar "topNames") (EApp (EFieldAccess (EVar "u") "scopeDecl") (EVar "d")))))) (EFieldAccess (EVar "u") "unitDecls")))
(DTypeSig false "stepText" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "stepText" ((PTuple (PVar "mid") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DData Public "EntryAnalysis" () ((variant "EntryAnalysis" (ConNamed (field "eaElab" (TyCon "ElabResult")) (field "eaStdlibDecls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "eaTarget" (TyCon "TargetInputs"))))) ())
(DTypeSig true "analyzeProgram" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyCon "EntryAnalysis"))))))
(DFunDef false "analyzeProgram" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EMatch (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (arm (PTuple (PVar "analysis") PWild PWild) () (EVar "analysis"))))
(DTypeSig true "analyzeProgramReport" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "analyzeProgramReport" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeKeyedReport") (EVar "None")) (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")))
(DTypeSig true "analyzeKeyedReport" (TyFun (TyApp (TyCon "Option") (TyCon "StepKeys")) (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "analyzeKeyedReport" ((PVar "keyed") (PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EBlock (DoLet false false (PVar "rtD") (EApp (EVar "resolvedRuntime") (EVar "resolved"))) (DoLet false false (PVar "coreD") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "modsD") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "elaborated") (PVar "report") (PVar "outputs")) (PVar "rows")) (EMatch (EVar "keyed") (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesKeyed") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (EListLit))))) (DoLet false false (PTuple (PVar "preludePub") (PVar "ownPub") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "preludeSchemes") (EApp (EVar "pubSchemes") (EVar "preludePub"))) (DoLet false false (PVar "named") (EApp (EVar "effectModules") (EVar "modsD"))) (DoLet false false (PVar "autoPrintCall") (EIf (EApp (EApp (EApp (EVar "shouldAutoPrintMain") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "coreD")) (EVar "modsD")) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "println"))) (EVar "preludeSchemes")) (EVar "None"))) (DoExpr (ETuple (ERecordCreate "EntryAnalysis" ((fa "eaElab" (EVar "elaborated")) (fa "eaStdlibDecls" (EIf (EBinOp "==" (EFieldAccess (EVar "outputs") "doServedModules") (ELit (LInt 0))) (EListLit) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "demId")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EListLit (ETuple (EFieldAccess (EVar "row") "demId") (EFieldAccess (EVar "row") "demDecls"))) (EListLit)))) (EVar "rows")))) (fa "eaTarget" (ERecordCreate "TargetInputs" ((fa "tiSchemes" (EBinOp "++" (EApp (EVar "pubSchemes") (EVar "ownPub")) (EVar "preludeSchemes"))) (fa "tiEntryDecls" (EApp (EVar "entryModuleDecls") (EVar "modsD"))) (fa "tiAutoPrintCall" (EVar "autoPrintCall")) (fa "tiCore" (EVar "coreD")) (fa "tiModules" (EVar "modsD")) (fa "tiRuntime" (EVar "rtD")) (fa "tiOutputs" (EApp (EApp (EApp (EVar "namedOutputs") (EVar "named")) (EVar "modsD")) (EVar "outputs"))) (fa "tiEffectModules" (EVar "named")) (fa "tiStdlibOwned" (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "tiModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "report")))))))) (EVar "report") (EVar "outputs")))))
(DTypeSig false "entryModuleDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "entryModuleDecls" ((PList)) (EListLit))
(DFunDef false "entryModuleDecls" ((PList (PTuple PWild (PVar "decls")))) (EVar "decls"))
(DFunDef false "entryModuleDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModuleDecls") (EVar "rest")))
(DData Public "PolicyOutcome" () ((variant "PolicyAccept" (ConPos (TyCon "String") (TyCon "Sample"))) (variant "PolicyReject" (ConPos (TyCon "String")))) ())
(DData Public "Sample" () ((variant "NoSample" (ConPos (TyCon "String"))) (variant "Sample" (ConPos (TyFun (TyCon "Unit") (TyCon "String"))))) ())
(DTypeSig true "sampleRunEnv" (TyCon "String"))
(DFunDef false "sampleRunEnv" () (ELit (LString "MEDAKA_POLICY_SAMPLE")))
(DTypeSig true "sampleReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "sampleReport" (PWild PWild (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild))) (EVar "out"))
(DFunDef false "sampleReport" ((PVar "target") (PVar "fnName") (PVar "ended")) (EBlock (DoLet false false (PVar "why") (EMatch (EVar "ended") (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": it ended with status "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "")))) (EApp (EApp (EDictApp "find") (EApp (EVar "hasText") (ELit (LString "runtime error [")))) (EApp (EVar "lines") (EVar "err"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "   the sample run of '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' on "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " failed: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n"))))))
(DTypeSig true "runCheckPolicy" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "runCheckPolicy" ((PVar "analysis") (PVar "allowStr") (PVar "fnName")) (EMatch (EApp (EVar "parsePolicy") (EVar "allowStr")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EApp (EApp (EVar "policyVerdict") (EVar "policy")) (EVar "analysis")) (EVar "fnName")))))
(DTypeSig false "labelDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))))))
(DFunDef false "labelDomain" ((PVar "domains") (PVar "atoms") (PVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "atom")) (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "atom") "label")) (EFieldAccess (EVar "atom") "origin"))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "atom")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "key")) (EBinOp "==" (EApp (EVar "qualifiedLabel") (EVar "atom")) (EVar "key"))))) (EVar "atoms"))))
(DTypeSig true "unplacedKey" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unplacedKey" ((PVar "policy") (PVar "analysis") (PVar "performed")) (EBlock (DoLet false true (PVar "placed") (ELam ((PTuple (PVar "mid") (PVar "label"))) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "key") (PVar "decls"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "analysis") "tiEffectModules")) (EApp (EVar "Some") (EVar "mid"))) (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "declaredEffects") (EVar "decls")))))) (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false true (PVar "covered") (ELam ((PVar "label")) (EApp (EApp (EDictApp "find") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (EVar "label")) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EVar "label")))))) (EVar "performed")))) (DoLet false true (PVar "misread") (ELam ((PTuple (PVar "key") (PVar "home"))) (EIf (EApp (EVar "placed") (EVar "home")) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EVar "key") (EVar "a")))) (EApp (EVar "covered") (EApp (EVar "snd") (EVar "home"))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "misread")) (EApp (EVar "qualifiedKeys") (EVar "policy"))) (arm (PList) () (EVar "None")) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) ((GBool (EApp (EVar "isBuiltinAtom") (EVar "atom")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label; `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` is the language's own, which only the key `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` grants, so write there what the run may do and take `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"` out"))))) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label, so it does not say what `\""))) (EApp (EVar "$core.display") (EApp (EVar "qualifiedLabel") (EVar "atom")))) (ELit (LString "\"` is granted; write that key, or take the other out")))))))))
(DTypeSig true "isBuiltinAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isBuiltinAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig true "declaredText" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "declaredText" ((PVar "policy") (PVar "refused")) (EBlock (DoLet false true (PVar "ungranted") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EVar "None")) (EBinOp "||" (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EFieldAccess (EVar "policy") "declared")) (EApp (EApp (EVar "contains") (EApp (EVar "qualifiedLabel") (EVar "a"))) (EFieldAccess (EVar "policy") "declared")))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "label"))) (EApp (EApp (EMethodRef "filter") (EVar "ungranted")) (EVar "refused")))) (arm (PList) () (ELit (LString ""))) (arm (PVar "named") () (EBinOp "++" (EBinOp "++" (ELit (LString "; `[package.capabilities]` names ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ", and that table states what a program needs: a policy grants under `[agent.capabilities]`"))))))))
(DTypeSig false "policyVerdict" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "policyVerdict" ((PVar "policy") (PVar "analysis") (PVar "fnName")) (EBlock (DoLet false false (PVar "schemes") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiSchemes")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "fnName")) (EVar "schemes")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))) (arm (PTuple (PCon "Some" (PVar "fnScheme")) (PCon "Ok" (PVar "manifest"))) () (EBlock (DoLet false false (PVar "fnEffects") (EFieldAccess (EVar "manifest") "atoms")) (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "domains") (EFieldAccess (EVar "outputs") "doEffectDomains")) (DoLet false false (PVar "granted") (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "manifestAllowedBy") (EVar "domains")) (EVar "manifest")) (EVar "granted")) (EApp (EApp (EApp (EVar "unplacedKey") (EVar "policy")) (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnEffects"))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "Some" (PVar "misplaced"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "misplaced"))) (ELit (LString "\n"))))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "None")) () (EBlock (DoLet false false (PVar "effStr") (EIf (EApp (EVar "listIsEmpty") (EVar "fnEffects")) (ELit (LString "pure")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "frozenAtomText")) (EVar "fnEffects")))) (ELit (LString ">"))))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "accepted. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires only "))) (EApp (EVar "$core.display") (EVar "effStr"))) (ELit (LString "\n")))) (DoLet false false (PVar "sample") (EIf (EApp (EVar "not") (EApp (EVar "takesAndReturnsString") (EVar "fnScheme"))) (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' is not a String -> String entry")))) (EMatch (EApp (EApp (EVar "unprovidedExterns") (EVar "fnName")) (EFieldAccess (EVar "analysis") "eaTarget")) (arm (PList) () (EApp (EVar "Sample") (ELam (PWild) (EApp (EApp (EApp (EVar "runPlugin") (EVar "fnName")) (EApp (EApp (EApp (EVar "bindingGrantArity") (EVar "outputs")) (EVar "fnName")) (EVar "fnScheme"))) (EFieldAccess (EVar "analysis") "eaElab"))))) (arm (PVar "names") () (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' reaches "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names"))))) (ELit (LString ", which the sample run does not provide")))))))) (DoExpr (EApp (EApp (EVar "PolicyAccept") (EVar "header")) (EVar "sample"))))) (arm (PTuple (PCon "PolicyRefused" PWild (PVar "lines")) PWild) () (EBlock (DoLet false true (PVar "admits") (ELam ((PVar "a")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "a")) (EApp (EVar "granted") (EVar "a"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "refused") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "admits") (EVar "a"))))) (EVar "fnEffects"))) (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "effectRoute") (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnName")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "refusedLike") (EVar "domains")) (EVar "granted"))) (EVar "refused")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires <"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "frozenAtomText")) (EVar "fnEffects"))))) (ELit (LString ">. Not permitted by policy {"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "grantLabels") (EApp (EApp (EVar "labelDomain") (EVar "domains")) (EVar "fnEffects"))) (EVar "policy"))))) (ELit (LString "}"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString "\n")))) (DoLet false false (PVar "via") (EBinOp "++" (EBinOp "++" (ELit (LString "   reached via: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "chain")))) (ELit (LString "\n")))) (DoExpr (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (EVar "header") (EVar "via")) (EApp (EVar "stringConcat") (EVar "lines"))))))))))) (arm (PTuple PWild (PCon "Err" (PVar "message"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EVar "message")) (ELit (LString "\n"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. no '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' entry found\n")))))))))
(DTypeSig false "takesAndReturnsString" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "takesAndReturnsString" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "mono"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" (PVar "arg") PWild (PVar "res")) () (EBinOp "&&" (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "arg"))) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "res"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isStringCon" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isStringCon" ((PCon "TCon" (PLit (LString "String")) PWild)) (EVar "True"))
(DFunDef false "isStringCon" ((PCon "TQual" (PVar "t") PWild)) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "t"))))
(DFunDef false "isStringCon" ((POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TFun" PWild PWild PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild))) (EVar "False"))
(DTypeSig false "listIsEmpty" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "listIsEmpty" ((PList)) (EVar "True"))
(DFunDef false "listIsEmpty" (PWild) (EVar "False"))
(DTypeSig false "paramToml" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramToml" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EVar "s"))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "pathSpelling") (EVar "s")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "programSpelling") (EVar "s")))) (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]")))) (arm (PCon "PProduct" (PVar "ax")) ((GBool (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "PProduct") (EVar "ax")))))) (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EApp (EVar "productTomlInline") (EVar "ax")))) (ELit (LString " }")))) (arm PWild () (ELit (LString "true")))))
(DTypeSig false "productTomlInline" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "productTomlInline" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "axisToToml")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))))
(DTypeSig false "axisToToml" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "String")))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "s")))) (ELit (LString ""))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PSet" (PCon "Some" (PVar "xs"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]"))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") PWild)) (EBinOp "++" (EVar "name") (ELit (LString " = true"))))
(DTypeSig false "quoteTok" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoteTok" ((PVar "s")) (EApp (EVar "escStr") (EVar "s")))
(DTypeSig true "manifestKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "manifestKey" ((PVar "atoms") (PVar "a")) (EIf (EApp (EApp (EVar "labelCollides") (EVar "atoms")) (EApp (EVar "atomLabel") (EVar "a"))) (EApp (EVar "qualifiedKey") (EVar "a")) (EApp (EVar "atomLabel") (EVar "a"))))
(DTypeSig false "labelCollides" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "labelCollides" ((PVar "atoms") (PVar "name")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "atomKey")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "b")) (EVar "name")))) (EVar "atoms"))))) (ELit (LInt 1))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "qualifiedKey" ((PVar "a")) (EApp (EVar "EP.qualifiedKey") (EVar "a")))
(DTypeSig true "unresolvedWhy" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "unresolvedWhy" ((PVar "a")) (EApp (EVar "EP.unresolvedWhy") (EVar "a")))
(DTypeSig false "joinTomlLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinTomlLines" ((PList)) (ELit (LString "")))
(DFunDef false "joinTomlLines" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinTomlLines") (EVar "xs")))) (ELit (LString ""))))
(DData Public "ManifestArgs" () ((variant "ManifestArgs" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))) ())
(DTypeSig true "runManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runManifest" ((PVar "analysis") (PVar "fnName")) (EApp (EApp (EMethodRef "map") (EVar "frozenManifestToml")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))))
(DTypeSig false "hostManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CapabilityManifest")))))
(DFunDef false "hostManifest" ((PVar "analysis") (PVar "name")) (EBlock (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "r") "entry") "binding") (EVar "name")))) (EFieldAccess (EVar "outputs") "doManifestRequests"))) (DoLet false false (PVar "executed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol")))) (EVar "named"))) (DoLet false false (PVar "selected") (EIf (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "executed")))) (EVar "executed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol"))))) (EVar "named")))) (DoExpr (EMatch (EVar "selected") (arm (PList (PVar "request")) () (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EVar "outputs") "doManifestRequests")) (EFieldAccess (EVar "outputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EApp (EVar "Ok") (EVar "manifest"))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "missing checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'"))))))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' entry requested"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))))
(DTypeSig false "isExecuted" (TyFun (TyCon "InvocationProtocol") (TyCon "Bool")))
(DFunDef false "isExecuted" ((PCon "ExecutedMain")) (EVar "True"))
(DFunDef false "isExecuted" ((PCon "HostInvocation")) (EVar "False"))
(DTypeSig false "frozenManifestToml" (TyFun (TyCon "CapabilityManifest") (TyCon "String")))
(DFunDef false "frozenManifestToml" ((PVar "manifest")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EFieldAccess (EVar "manifest") "atoms"))) (DoExpr (EBinOp "++" (ELit (LString "[package.capabilities]\n")) (EApp (EVar "joinTomlLines") (EApp (EApp (EMethodRef "map") (EApp (EVar "frozenAtomToml") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (EApp (EVar "keyedByModule") (EVar "manifest"))))) (EFieldAccess (EVar "manifest") "atoms")))))))
(DTypeSig false "frozenKey" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyCon "FrozenAtom") (TyCon "String")))))
(DFunDef false "frozenKey" ((PVar "labels") (PVar "apart") (PVar "a")) (EBlock (DoLet false false (PVar "shared") (EApp (EVar "snd") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (DoLet false false (PVar "key") (EIf (EBinOp "||" (EVar "shared") (EApp (EVar "apart") (EVar "a"))) (EApp (EVar "qualifiedLabel") (EVar "a")) (EFieldAccess (EVar "a") "label"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EFieldAccess (EVar "a") "label")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))))
(DTypeSig false "keyedByModule" (TyFun (TyCon "CapabilityManifest") (TyFun (TyCon "FrozenAtom") (TyCon "Bool"))))
(DFunDef false "keyedByModule" ((PVar "manifest") (PVar "a")) (EBinOp "&&" (EApp (EVar "isExecuted") (EFieldAccess (EFieldAccess (EVar "manifest") "request") "protocol")) (EApp (EVar "borrowsHostName") (EVar "a"))))
(DTypeSig false "borrowsHostName" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "borrowsHostName" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EApp (EVar "isGatedLabel") (EFieldAccess (EVar "a") "label"))) (arm PWild () (EVar "False"))))
(DData Public "GrantLine" () ((variant "GrantLine" (ConNamed (field "granted" (TyCon "FrozenAtom")) (field "key" (TyCon "String")) (field "line" (TyCon "String"))))) ())
(DTypeSig true "capabilityGrants" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "GrantLine"))))))
(DFunDef false "capabilityGrants" ((PVar "apart") (PVar "atoms") (PVar "wanted")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EVar "atoms"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (ELam ((PVar "a")) (EBinOp "||" (EApp (EVar "apart") (EVar "a")) (EApp (EVar "borrowsHostName") (EVar "a")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ERecordCreate "GrantLine" ((fa "granted" (EVar "a")) (fa "key" (EApp (EVar "key") (EVar "a"))) (fa "line" (EApp (EVar "fst") (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")))))))) (EVar "wanted")))))
(DTypeSig false "indexFrozenLabel" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "FrozenAtom") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "indexFrozenLabel" ((PVar "labels") (PVar "atom")) (EBlock (DoLet false false (PVar "origin") (EApp (EVar "frozenOrigin") (EFieldAccess (EVar "atom") "origin"))) (DoLet false false (PTuple (PVar "first") (PVar "collision")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "origin") (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "atom") "label")) (EVar "labels")))) (DoExpr (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "atom") "label")) (ETuple (EVar "first") (EBinOp "||" (EVar "collision") (EBinOp "/=" (EVar "first") (EVar "origin"))))) (EVar "labels")))))
(DTypeSig false "frozenOrigin" (TyFun (TyCon "TyConOrigin") (TyCon "String")))
(DFunDef false "frozenOrigin" ((PCon "OriginModule" (PVar "mid"))) (EBinOp "++" (ELit (LString "module:")) (EVar "mid")))
(DFunDef false "frozenOrigin" ((PCon "OriginBuiltin")) (ELit (LString "builtin")))
(DFunDef false "frozenOrigin" ((PCon "OriginUnresolved")) (ELit (LString "unresolved")))
(DTypeSig false "frozenAtomToml" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyCon "String"))))
(DFunDef false "frozenAtomToml" ((PVar "key") (PVar "a")) (EMatch (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")) (arm (PTuple (PVar "line") (PList)) () (EVar "line")) (arm (PTuple (PVar "line") (PVar "vars")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "  # unresolved: "))) (EApp (EVar "$core.display") (EApp (EVar "frozenVariablesWhy") (EVar "vars")))) (ELit (LString ""))))))
(DTypeSig false "frozenAtomGrant" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "FrozenVariable"))))))
(DFunDef false "frozenAtomGrant" ((PVar "key") (PVar "a")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "key") (EVar "a"))) (DoExpr (EMatch (EApp (EVar "frozenConsts") (EFieldAccess (EVar "a") "authority")) (arm (PCon "Some" (PVar "ps")) ((GBool (EApp (EApp (EVar "anyList") (EVar "pathClimbs")) (EVar "ps")))) (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EListLit))) (arm (PCon "Some" (PList (PVar "p"))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "paramToml") (EVar "p")))) (ELit (LString ""))) (EListLit))) (arm (PCon "Some" (PAs "ps" (PCons PWild (PCons PWild PWild)))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "paramToml")) (EVar "ps"))))) (ELit (LString "]"))) (EListLit))) (arm PWild () (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EApp (EVar "FV.values") (EApp (EApp (EVar "frozenVars") (EFieldAccess (EVar "a") "authority")) (EVar "Map.empty")))))))))
(DTypeSig false "frozenConsts" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "frozenConsts" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "Some") (EListLit (EVar "p"))))
(DFunDef false "frozenConsts" ((PCon "FrozenJoin" (PVar "members"))) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (EVar "identity"))) (EApp (EVar "frozenConstantMembers") (EVar "members"))))
(DFunDef false "frozenConsts" (PWild) (EVar "None"))
(DTypeSig false "frozenConstantMembers" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAuthority")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "frozenConstantMembers" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "frozenConstantMembers" ((PCons (PVar "member") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConsts") (EVar "member"))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConstantMembers") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Some") (EBinOp "::" (EVar "ps") (EVar "more"))))))))
(DTypeSig false "frozenVarName" (TyFun (TyCon "FrozenVariable") (TyCon "String")))
(DFunDef false "frozenVarName" ((PVar "v")) (EApp (EApp (EVar "optionOr") (EBinOp "++" (ELit (LString "k")) (EApp (EVar "intToString") (EFieldAccess (EVar "v") "localId")))) (EFieldAccess (EVar "v") "sourceName")))
(DTypeSig false "frozenVars" (TyFun (TyCon "FrozenAuthority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")))))
(DFunDef false "frozenVars" ((PCon "FrozenVar" (PVar "v")) (PVar "vars")) (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "v") "localId")) (EVar "v")) (EVar "vars")))
(DFunDef false "frozenVars" ((PCon "FrozenJoin" (PVar "members")) (PVar "vars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EVar "a")) (EVar "acc")))) (EVar "vars")) (EVar "members")))
(DFunDef false "frozenVars" ((PCon "FrozenProduct" (PVar "axes")) (PVar "vars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EApp (EVar "snd") (EVar "a"))) (EVar "acc")))) (EVar "vars")) (EVar "axes")))
(DFunDef false "frozenVars" ((PCon "FrozenConst" PWild) (PVar "vars")) (EVar "vars"))
(DTypeSig false "frozenVariablesWhy" (TyFun (TyApp (TyCon "List") (TyCon "FrozenVariable")) (TyCon "String")))
(DFunDef false "frozenVariablesWhy" ((PVar "vars")) (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "frozenVarName") (EVar "v"))) (ELit (LString "`"))))) (EVar "vars")) (arm (PList (PVar "one")) () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variable ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (arm (PVar "names") () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variables ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))
(DTypeSig true "frozenAtomText" (TyFun (TyCon "FrozenAtom") (TyCon "String")))
(DFunDef false "frozenAtomText" ((PVar "atom")) (EMatch (EFieldAccess (EVar "atom") "authority") (arm (PCon "FrozenJoin" (PList)) () (EBinOp "++" (EFieldAccess (EVar "atom") "label") (ELit (LString " {}")))) (arm (PCon "FrozenJoin" (PVar "members")) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EFieldAccess (EVar "atom") "label") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (arm (PVar "authority") () (EBinOp "++" (EFieldAccess (EVar "atom") "label") (EApp (EVar "frozenAuthorityText") (EVar "authority"))))))
(DTypeSig false "frozenAuthorityText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "drender") (EVar "p")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenVar" (PVar "v"))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "frozenVarName") (EVar "v"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PList))) (ELit (LString " {}")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenProduct" (PVar "axes"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "frozenAxisText") (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PCon "FrozenConst" (PVar "p")) () (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "p")))) (arm PWild () (EVar "True"))))) (EVar "axes"))))))
(DTypeSig false "frozenAxisText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAxisText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "renderAxisVal") (EVar "p")))
(DFunDef false "frozenAxisText" ((PCon "FrozenVar" (PVar "v"))) (EApp (EVar "frozenVarName") (EVar "v")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PList))) (ELit (LString "{}")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (EVar "frozenAxisText")) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAxisText" ((PVar "authority")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "authority")))) (ELit (LString ")"))))
(DTypeSig true "manifestToAllowStr" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "manifestToAllowStr" ((PVar "atoms")) (EBlock (DoLet false false (PVar "toks") (EApp (EApp (EDictApp "flatMap") (EVar "atomToAllowToks")) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "toks")))))
(DTypeSig false "atomToAllowToks" (TyFun (TyCon "Atom") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomToAllowToks" ((PVar "a")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "atomLabel") (EVar "a"))) (DoExpr (EMatch (EApp (EVar "authConsts") (EApp (EVar "atomAuth") (EVar "a"))) (arm (PCon "Some" (PVar "ps")) ((GBool (EApp (EApp (EVar "anyList") (EVar "pathClimbs")) (EVar "ps")))) (EListLit (EVar "label"))) (arm (PCon "Some" (PAs "ps" (PCons PWild PWild))) () (EApp (EApp (EMethodRef "map") (EApp (EVar "paramAllowTok") (EVar "label"))) (EVar "ps"))) (arm PWild () (EListLit (EVar "label")))))))
(DTypeSig false "paramAllowTok" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "String"))))
(DFunDef false "paramAllowTok" ((PVar "label") (PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "pathSpelling") (EVar "s")))) (ELit (LString "")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "programSpelling") (EVar "s")))) (ELit (LString "")))) (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "={"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "xs")))) (ELit (LString "}")))) (arm (PCon "PProduct" (PVar "ax")) ((GBool (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "PProduct") (EVar "ax")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "productAllowRhs") (EVar "ax")))) (ELit (LString "")))) (arm PWild () (EVar "label"))))
(DTypeSig false "productAllowRhs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "productAllowRhs" ((PVar "ax")) (EApp (EVar "joinSemiTok") (EApp (EApp (EDictApp "flatMap") (EVar "axisToAllow")) (EVar "ax"))))
(DTypeSig false "axisToAllow" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "axisToAllow" ((PTuple (PVar "name") (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "=\""))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\"")))))
(DFunDef false "axisToAllow" ((PTuple (PVar "name") (PCon "PSet" (PCon "Some" (PVar "xs"))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "={"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "xs")))) (ELit (LString "}")))))
(DFunDef false "axisToAllow" (PWild) (EListLit))
(DTypeSig false "joinSemiTok" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSemiTok" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EVar "xs")))
