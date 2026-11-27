# META
source_lines=303
stages=DESUGAR,MARK
# SOURCE
{- manifest.mdk — the one reader of a `medaka.toml` text, and typed accessors
   for its schema.

   `readManifestText` reads a manifest's text into its lines: each a section
   header, a key with its value, or a line the reader refuses, with its line
   number.  It reads with `stdlib/toml.mdk`: a line means what `toml.parse`
   reads it as in its section, and a line `toml.parse` refuses is refused, so
   the forms a manifest may use are exactly the forms `toml.parse` reads.  It
   knows TOML, not the schema: what a section or a key means stays with the
   module that reads it.

   `medaka.toml`'s field layout is the COMPILER's business, not the standard
   library's (I-1): a user reading `docs/stdlib/toml.md` should find a general
   TOML reader, not four functions about a file format they may never write.
   These accessors live here rather than in `stdlib/toml.mdk`, and must
   not move back.

   The ruling that put them here is "manifest-schema accessors do not live in
   a general TOML module", so this file stays correct whichever general module
   supplies `Toml`/`getString`/`getArray` — `stdlib/toml.mdk` today, parsec
   if #2240 retires it. -}

import toml.{Toml(..), TomlValue(..), getString, getArray, parse}
import list as L
import string.{
  startsWith, lines, trimAscii, contains, drop, indexOf, stripPrefix,
  stripSuffix, toChars
}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}

-- ── the lines of a manifest ─────────────────────────────────────────────────

-- The value a refused line opens and does not close on that line, with the key
-- it is the value of: a multi-line string, or an array without its `]`.  TOML
-- continues such a value on the lines after it.  Neither is a failure of the
-- other.
-- lint-disable-next-line rule-clone-type
public export data Opener =
  | OpensString String
  | OpensArray String
  deriving (Eq, Debug)

-- One line of a manifest, with its 1-based number and its text.  A header
-- carries the section it opens, named as `toml.parse` qualifies the keys under
-- it (`gate.1` under the second `[[gate]]`), and whether it opens an element
-- of an array of tables.  A key carries its section (`""` before any header),
-- the key as `toml.parse` returns it, quotes kept, and its value.  A refused
-- line carries `toml.parse`'s reason and the value it opens, if it opens one.
-- A blank or comment line is no line of the list.
public export data ManifestLine =
  | HeaderLine Int String Bool String
  | KeyLine Int String String TomlValue String
  | RefusedLine Int String String (Option Opener)
  deriving (Eq, Debug)

{- | The lines of a manifest's text, read as `toml.parse` reads them.

   One byte order mark before the text is dropped.  After a line that opens a
   multi-line string or array no line is read, because a line inside one
   would be read as what it is not.

   > readManifestText "[package]\nname = \"app\" # c"
   [HeaderLine 1 "package" False "[package]", KeyLine 2 "package" "name" (TString "app") "name = \"app\" # c"]

   > readManifestText "[package]\nnotes = \"\"\"\n[dependencies]\n\"\"\""
   [HeaderLine 1 "package" False "[package]", RefusedLine 2 "notes = \"\"\"" "trailing content after value for key 'notes': \"" (Some (OpensString "notes"))] -}
export
readManifestText : String -> List ManifestLine
readManifestText text =
  readFrom 1 "" omEmpty (lines (optionOr text (stripPrefix "﻿" text)))

-- > readManifestText "[[gate]]\nk = 1\n[[gate]]\n[ ]\nk = true"
-- [HeaderLine 1 "gate.0" True "[[gate]]", KeyLine 2 "gate.0" "k" (TInt 1) "k = 1", HeaderLine 3 "gate.1" True "[[gate]]", HeaderLine 4 "" False "[ ]", KeyLine 5 "" "k" (TBool True) "k = true"]
-- > readManifestText "m = vendor\n\n# c\nk = 1"
-- [RefusedLine 1 "m = vendor" "unsupported value for key 'm': vendor (expected a quoted string, a string array, an integer, or true/false)" None, KeyLine 4 "" "k" (TInt 1) "k = 1"]

-- The lines from [n] on, in [section], with the count of `[[name]]` headers
-- seen so far for each name.
readFrom : Int -> String -> OrdMap Int -> List String -> List ManifestLine
readFrom _ _ _ [] = []
readFrom n section counts (l :: rest) = match lineReading l
  Blank => readFrom (n + 1) section counts rest
  Key k v => KeyLine n section k v l :: readFrom (n + 1) section counts rest
  Table name => HeaderLine n name False l :: readFrom (n + 1) name counts rest
  ArrayTable name =>
    let idx = optionOr 0 (omLookup name counts)
    let opened = "\{name}.\{intToString idx}"
    HeaderLine n opened True l
      :: readFrom (n + 1) opened (omInsert name (idx + 1) counts) rest
  Refused why => match openerOf l
    Some opens => [RefusedLine n l why (Some opens)]
    None => RefusedLine n l why None :: readFrom (n + 1) section counts rest

-- What `toml.parse` reads one line as.
data Reading =
  | Blank
  | Key String TomlValue
  | Table String
  | ArrayTable String
  | Refused String

-- `toml` exports the reading of a whole document only, and its grammar is
-- line-local: each line is read on its own, in its section.  So a line's
-- reading is that of the document holding the line alone.
lineReading : String -> Reading
lineReading l = match parse l
  Err why => Refused why
  Ok (Toml [(k, v)]) => Key k v
  Ok _ => headerReading l

-- A line `toml.parse` reads as no key: a blank line, a comment or a header.  A
-- key `k` written after it tells them apart: a blank line leaves `k`
-- unqualified, a `[name]` header qualifies it as `name.k` however often it is
-- written, and a `[[name]]` header opens element 0, then element 1.  A header
-- naming the top-level table (`[ ]`) leaves `k` unqualified too, but only it
-- takes `k` out of a section opened before it.
headerReading : String -> Reading
headerReading l =
  let once = probedKey "\{l}\nk = 0"
  let twice = probedKey "\{l}\n\{l}\nk = 0"
  if once /= twice then
    ArrayTable (optionOr once (stripSuffix ".0.k" once))
  else if once /= "k" then
    Table (optionOr once (stripSuffix ".k" once))
  else if probedKey "[s]\n\{l}\nk = 0" == "k" then
    Table ""
  else
    Blank

-- The first key of the document [text], qualified, or "" when it has none.
probedKey : String -> String
probedKey text = match parse text
  Ok (Toml ((k, _) :: _)) => k
  _ => ""

-- The value the refused line [line] opens, if it opens one: a value that
-- starts with `"""` or `'''` and does not close on the line, or a `[` whose
-- array does not close on the line.
openerOf : String -> Option Opener
openerOf line = do
  eq <- indexOf "=" line
  let key = trimAscii (stringSlice 0 eq line)
  let value = trimAscii (stringSlice (eq + 1) (stringLength line) line)
  if startsWith "\"\"\"" value then
    if closesBasic (charsOf (drop 3 value)) then
      None
    else
      Some (OpensString key)
  else if startsWith "'''" value then
    if contains "'''" (drop 3 value) then None else Some (OpensString key)
  else if startsWith "[" value && not (arrayCloses 0 (charsOf value)) then
    Some (OpensArray key)
  else
    None

charsOf : String -> List Char
charsOf s = toList (toChars s)

-- Whether the text after a `"""` closes the string it opens: three quotes, a
-- quote escaped by a backslash not among them.
closesBasic : List Char -> Bool
closesBasic [] = False
closesBasic (c :: rest)
  | c == '\\' = closesBasic (L.drop 1 rest)
  | c == '"' && L.take 2 rest == ['"', '"'] = True
  | otherwise = closesBasic rest

-- Whether an array closes on its line: its brackets, [depth] of them open
-- before [cs], balance outside quoted strings and before a comment.
arrayCloses : Int -> List Char -> Bool
arrayCloses _ [] = False
arrayCloses depth (c :: rest)
  | c == '[' = arrayCloses (depth + 1) rest
  | c == ']' = depth == 1 || arrayCloses (depth - 1) rest
  | c == '"' = arrayCloses depth (afterQuote '"' rest)
  | c == '\'' = arrayCloses depth (afterQuote '\'' rest)
  | c == '#' = False
  | otherwise = arrayCloses depth rest

-- The characters after the [quote] that closes a string; a backslash escapes
-- the character after it in a double-quoted string.
afterQuote : Char -> List Char -> List Char
afterQuote _ [] = []
afterQuote quote (c :: rest)
  | c == quote = rest
  | c == '\\' && quote == '"' = afterQuote quote (L.drop 1 rest)
  | otherwise = afterQuote quote rest

{- | The lines of `<dir>/medaka.toml`, or `None` when there is no manifest or
   it cannot be read. -}
export
readManifestAt : String -> <IO> Option (List ManifestLine)
readManifestAt dir =
  let path = "\{dir}/medaka.toml"
  if fileExists path then match readFile path
    Err _ => None
    Ok src => Some (readManifestText src)
  else
    None

-- ── accessors over a parsed document ────────────────────────────────────────

{- | `name` from a parsed `[package]` section, or `None` when it is absent.

   > packageName (okDoc "[package]\nname = \"my-project\"\nversion = \"0.1.0\"")
   Some "my-project"

   > packageName (okDoc "[package]\nversion = \"0.1.0\"")
   None -}
export
packageName : Toml -> Option String
packageName doc = getString "package.name" doc

{- | `version` from a parsed `[package]` section, or `None` when it is absent.

   > packageVersion (okDoc "[package]\nname = \"x\"\nversion = \"2.3.4\"")
   Some "2.3.4"

   > packageVersion (okDoc "[package]\nname = \"x\"")
   None -}
export
packageVersion : Toml -> Option String
packageVersion doc = getString "package.version" doc

{- | `entry` from a parsed `[package]` section, or `None` when it is absent.

   > packageEntry (okDoc "[package]\nname = \"x\"\nentry = \"src/main.mdk\"")
   Some "src/main.mdk"

   > packageEntry (okDoc "[package]\nname = \"x\"")
   None -}
export
packageEntry : Toml -> Option String
packageEntry doc = getString "package.entry" doc

{- | `members` from a parsed `[workspace]` section, or `None` when there is no
   `[workspace]` section.

   > workspaceMembers (okDoc "[workspace]\nmembers = [\"pkgs/core\", \"pkgs/net\"]")
   Some ["pkgs/core", "pkgs/net"]

   > workspaceMembers (okDoc "[package]\nname = \"x\"")
   None -}
export
workspaceMembers : Toml -> Option (List String)
workspaceMembers doc = getArray "workspace.members" doc

{- | `profile` from a parsed `[target]` section, `Ok None` when the manifest
   states no `[target]` key at all, and `Err` with the reason when it states
   one but no profile can be read from it.  A target that cannot be read is
   never treated as no target.

   > targetProfile (okDoc "[target]\nprofile = \"wasmgc/edge\"")
   Ok (Some "wasmgc/edge")

   > targetProfile (okDoc "[package]\nname = \"x\"")
   Ok None

   > targetProfile (okDoc "[target]\nprofile = 42")
   Err "`profile` is not a string; write a profile name, such as `profile = \"wasmgc/node\"`"

   > targetProfile (okDoc "[target]\nprofil = \"wasmgc/node\"")
   Err "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`" -}
export
targetProfile : Toml -> Result String (Option String)
targetProfile (Toml kvs) =
  match filter (kv => startsWith "target." (fst kv)) kvs
    [] => Ok None
    stated => match L.lookup "target.profile" stated
      Some (TString p) => Ok (Some p)
      Some _ =>
        Err
          "`profile` is not a string; write a profile name, such as `profile = \"wasmgc/node\"`"
      None =>
        Err
          "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"

{- | True if the manifest text has a `[target]` header line.  A manifest the
   TOML subset reader rejects is only a `[target]` refusal when it states one;
   otherwise its other readers (`allow-internal`, the loader's scanner) keep
   their own verdicts on it.

   > statesTargetSection "[package]\nname = \"x\"\n[target]\nprofile = \"a\""
   True

   > statesTargetSection "[package]\nname = \"x\"\nallow-internal = true-ish"
   False

   > statesTargetSection "[target.extra]\nk = 1"
   True -}
export
statesTargetSection : String -> Bool
statesTargetSection text =
  any (l => startsWith "[target" (trimAscii l)) (lines text)

-- Doctest helper: parse a known-good TOML source.  A parse failure here would
-- be a bug in the fixture, not in the accessor under test, so it panics rather
-- than degrading the doctest to a `None` that looks like an absent key.
okDoc : String -> Toml
okDoc src = match parse src
  Ok doc => doc
  Err e =>
    panic (stringConcat ["manifest doctest fixture failed to parse: ", e])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "getString" false) (mem "getArray" false) (mem "parse" false))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("string") ((mem "startsWith" false) (mem "lines" false) (mem "trimAscii" false) (mem "contains" false) (mem "drop" false) (mem "indexOf" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "toChars" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DData Public "Opener" () ((variant "OpensString" (ConPos (TyCon "String"))) (variant "OpensArray" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Opener")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OpensString" (PVar "$der$a0")) (PCon "OpensString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OpensArray" (PVar "$der$a0")) (PCon "OpensArray" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Opener")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OpensString" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensString ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OpensArray" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensArray ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ManifestLine" () ((variant "HeaderLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Bool") (TyCon "String"))) (variant "KeyLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyCon "TomlValue") (TyCon "String"))) (variant "RefusedLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))) ())
(DImpl true "Eq" ((TyCon "ManifestLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "HeaderLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "KeyLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "RefusedLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ManifestLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HeaderLine ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyLine ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RefusedLine ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "readManifestText" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ManifestLine"))))
(DFunDef false "readManifestText" ((PVar "text")) (EApp (EApp (EApp (EApp (EVar "readFrom") (ELit (LInt 1))) (ELit (LString ""))) (EVar "omEmpty")) (EApp (EVar "lines") (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "﻿"))) (EVar "text"))))))
(DTypeSig false "readFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ManifestLine")))))))
(DFunDef false "readFrom" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "readFrom" ((PVar "n") (PVar "section") (PVar "counts") (PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EVar "lineReading") (EVar "l")) (arm (PCon "Blank") () (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))) (arm (PCon "Key" (PVar "k") (PVar "v")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "KeyLine") (EVar "n")) (EVar "section")) (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest")))) (arm (PCon "Table" (PVar "name")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "name")) (EVar "False")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "name")) (EVar "counts")) (EVar "rest")))) (arm (PCon "ArrayTable" (PVar "name")) () (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "counts")))) (DoLet false false (PVar "opened") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "idx")))) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "opened")) (EVar "True")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "opened")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (EVar "idx") (ELit (LInt 1)))) (EVar "counts"))) (EVar "rest")))))) (arm (PCon "Refused" (PVar "why")) () (EMatch (EApp (EVar "openerOf") (EVar "l")) (arm (PCon "Some" (PVar "opens")) () (EListLit (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EApp (EVar "Some") (EVar "opens"))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))))))))
(DData Private "Reading" () ((variant "Blank" (ConPos)) (variant "Key" (ConPos (TyCon "String") (TyCon "TomlValue"))) (variant "Table" (ConPos (TyCon "String"))) (variant "ArrayTable" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DTypeSig false "lineReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "lineReading" ((PVar "l")) (EMatch (EApp (EVar "parse") (EVar "l")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Refused") (EVar "why"))) (arm (PCon "Ok" (PCon "Toml" (PList (PTuple (PVar "k") (PVar "v"))))) () (EApp (EApp (EVar "Key") (EVar "k")) (EVar "v"))) (arm (PCon "Ok" PWild) () (EApp (EVar "headerReading") (EVar "l")))))
(DTypeSig false "headerReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "headerReading" ((PVar "l")) (EBlock (DoLet false false (PVar "once") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoLet false false (PVar "twice") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoExpr (EIf (EBinOp "/=" (EVar "once") (EVar "twice")) (EApp (EVar "ArrayTable") (EApp (EApp (EVar "optionOr") (EVar "once")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".0.k"))) (EVar "once")))) (EIf (EBinOp "/=" (EVar "once") (ELit (LString "k"))) (EApp (EVar "Table") (EApp (EApp (EVar "optionOr") (EVar "once")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".k"))) (EVar "once")))) (EIf (EBinOp "==" (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "[s]\n")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0")))) (ELit (LString "k"))) (EApp (EVar "Table") (ELit (LString ""))) (EVar "Blank")))))))
(DTypeSig false "probedKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "probedKey" ((PVar "text")) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PCon "Toml" (PCons (PTuple (PVar "k") PWild) PWild))) () (EVar "k")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "openerOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))
(DFunDef false "openerOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (ELit (LString "="))) (EVar "line"))) (ELam ((PVar "eq")) (ELet false (PVar "key") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "eq")) (EVar "line"))) (ELet false (PVar "value") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "eq") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\"\"\""))) (EVar "value")) (EIf (EApp (EVar "closesBasic") (EApp (EVar "charsOf") (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EVar "value")))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "OpensString") (EVar "key")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "'''"))) (EVar "value")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "'''"))) (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EVar "value"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "OpensString") (EVar "key")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "value")) (EApp (EVar "not") (EApp (EApp (EVar "arrayCloses") (ELit (LInt 0))) (EApp (EVar "charsOf") (EVar "value"))))) (EApp (EVar "Some") (EApp (EVar "OpensArray") (EVar "key"))) (EVar "None")))))))))
(DTypeSig false "charsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "charsOf" ((PVar "s")) (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "s"))))
(DTypeSig false "closesBasic" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "closesBasic" ((PList)) (EVar "False"))
(DFunDef false "closesBasic" ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "closesBasic") (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EApp (EApp (EVar "L.take") (ELit (LInt 2))) (EVar "rest")) (EListLit (ELit (LChar "\"")) (ELit (LChar "\""))))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "closesBasic") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arrayCloses" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "arrayCloses" (PWild (PList)) (EVar "False"))
(DFunDef false "arrayCloses" ((PVar "depth") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EVar "arrayCloses") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "]"))) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EApp (EApp (EVar "arrayCloses") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EApp (EApp (EVar "afterQuote") (ELit (LChar "\""))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EApp (EApp (EVar "afterQuote") (ELit (LChar "'"))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "afterQuote" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "afterQuote" (PWild (PList)) (EListLit))
(DFunDef false "afterQuote" ((PVar "quote") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (EVar "quote")) (EVar "rest") (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "==" (EVar "quote") (ELit (LChar "\"")))) (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "readManifestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ManifestLine"))))))
(DFunDef false "readManifestAt" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Some") (EApp (EVar "readManifestText") (EVar "src"))))) (EVar "None")))))
(DTypeSig true "packageName" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageName" ((PVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "package.name"))) (EVar "doc")))
(DTypeSig true "packageVersion" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageVersion" ((PVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "package.version"))) (EVar "doc")))
(DTypeSig true "packageEntry" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageEntry" ((PVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "package.entry"))) (EVar "doc")))
(DTypeSig true "workspaceMembers" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "workspaceMembers" ((PVar "doc")) (EApp (EApp (EVar "getArray") (ELit (LString "workspace.members"))) (EVar "doc")))
(DTypeSig true "targetProfile" (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "targetProfile" ((PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "kv")) (EApp (EApp (EVar "startsWith") (ELit (LString "target."))) (EApp (EVar "fst") (EVar "kv"))))) (EVar "kvs")) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PVar "stated") () (EMatch (EApp (EApp (EVar "L.lookup") (ELit (LString "target.profile"))) (EVar "stated")) (arm (PCon "Some" (PCon "TString" (PVar "p"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "p")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "`profile` is not a string; write a profile name, such as `profile = \"wasmgc/node\"`")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"))))))))
(DTypeSig true "statesTargetSection" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "statesTargetSection" ((PVar "text")) (EApp (EApp (EVar "any") (ELam ((PVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "[target"))) (EApp (EVar "trimAscii") (EVar "l"))))) (EApp (EVar "lines") (EVar "text"))))
(DTypeSig false "okDoc" (TyFun (TyCon "String") (TyCon "Toml")))
(DFunDef false "okDoc" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "stringConcat") (EListLit (ELit (LString "manifest doctest fixture failed to parse: ")) (EVar "e")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "getString" false) (mem "getArray" false) (mem "parse" false))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("string") ((mem "startsWith" false) (mem "lines" false) (mem "trimAscii" false) (mem "contains" false) (mem "drop" false) (mem "indexOf" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "toChars" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DData Public "Opener" () ((variant "OpensString" (ConPos (TyCon "String"))) (variant "OpensArray" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Opener")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OpensString" (PVar "$der$a0")) (PCon "OpensString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OpensArray" (PVar "$der$a0")) (PCon "OpensArray" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Opener")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OpensString" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensString ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OpensArray" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensArray ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ManifestLine" () ((variant "HeaderLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Bool") (TyCon "String"))) (variant "KeyLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyCon "TomlValue") (TyCon "String"))) (variant "RefusedLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))) ())
(DImpl true "Eq" ((TyCon "ManifestLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "HeaderLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "KeyLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "RefusedLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ManifestLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HeaderLine ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyLine ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RefusedLine ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "readManifestText" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ManifestLine"))))
(DFunDef false "readManifestText" ((PVar "text")) (EApp (EApp (EApp (EApp (EVar "readFrom") (ELit (LInt 1))) (ELit (LString ""))) (EVar "omEmpty")) (EApp (EVar "lines") (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "﻿"))) (EVar "text"))))))
(DTypeSig false "readFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ManifestLine")))))))
(DFunDef false "readFrom" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "readFrom" ((PVar "n") (PVar "section") (PVar "counts") (PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EVar "lineReading") (EVar "l")) (arm (PCon "Blank") () (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))) (arm (PCon "Key" (PVar "k") (PVar "v")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "KeyLine") (EVar "n")) (EVar "section")) (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest")))) (arm (PCon "Table" (PVar "name")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "name")) (EVar "False")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "name")) (EVar "counts")) (EVar "rest")))) (arm (PCon "ArrayTable" (PVar "name")) () (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "counts")))) (DoLet false false (PVar "opened") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "idx")))) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "opened")) (EVar "True")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "opened")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (EVar "idx") (ELit (LInt 1)))) (EVar "counts"))) (EVar "rest")))))) (arm (PCon "Refused" (PVar "why")) () (EMatch (EApp (EVar "openerOf") (EVar "l")) (arm (PCon "Some" (PVar "opens")) () (EListLit (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EApp (EVar "Some") (EVar "opens"))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))))))))
(DData Private "Reading" () ((variant "Blank" (ConPos)) (variant "Key" (ConPos (TyCon "String") (TyCon "TomlValue"))) (variant "Table" (ConPos (TyCon "String"))) (variant "ArrayTable" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DTypeSig false "lineReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "lineReading" ((PVar "l")) (EMatch (EApp (EVar "parse") (EVar "l")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Refused") (EVar "why"))) (arm (PCon "Ok" (PCon "Toml" (PList (PTuple (PVar "k") (PVar "v"))))) () (EApp (EApp (EVar "Key") (EVar "k")) (EVar "v"))) (arm (PCon "Ok" PWild) () (EApp (EVar "headerReading") (EVar "l")))))
(DTypeSig false "headerReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "headerReading" ((PVar "l")) (EBlock (DoLet false false (PVar "once") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoLet false false (PVar "twice") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoExpr (EIf (EBinOp "/=" (EVar "once") (EVar "twice")) (EApp (EVar "ArrayTable") (EApp (EApp (EVar "optionOr") (EVar "once")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".0.k"))) (EVar "once")))) (EIf (EBinOp "/=" (EVar "once") (ELit (LString "k"))) (EApp (EVar "Table") (EApp (EApp (EVar "optionOr") (EVar "once")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".k"))) (EVar "once")))) (EIf (EBinOp "==" (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "[s]\n")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0")))) (ELit (LString "k"))) (EApp (EVar "Table") (ELit (LString ""))) (EVar "Blank")))))))
(DTypeSig false "probedKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "probedKey" ((PVar "text")) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PCon "Toml" (PCons (PTuple (PVar "k") PWild) PWild))) () (EVar "k")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "openerOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))
(DFunDef false "openerOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (ELit (LString "="))) (EVar "line"))) (ELam ((PVar "eq")) (ELet false (PVar "key") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EMethodRef "eq")) (EVar "line"))) (ELet false (PVar "value") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EMethodRef "eq") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\"\"\""))) (EVar "value")) (EIf (EApp (EVar "closesBasic") (EApp (EVar "charsOf") (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EVar "value")))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "OpensString") (EVar "key")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "'''"))) (EVar "value")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "'''"))) (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EVar "value"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "OpensString") (EVar "key")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "value")) (EApp (EVar "not") (EApp (EApp (EVar "arrayCloses") (ELit (LInt 0))) (EApp (EVar "charsOf") (EVar "value"))))) (EApp (EVar "Some") (EApp (EVar "OpensArray") (EVar "key"))) (EVar "None")))))))))
(DTypeSig false "charsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "charsOf" ((PVar "s")) (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "s"))))
(DTypeSig false "closesBasic" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "closesBasic" ((PList)) (EVar "False"))
(DFunDef false "closesBasic" ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "closesBasic") (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EApp (EApp (EVar "L.take") (ELit (LInt 2))) (EVar "rest")) (EListLit (ELit (LChar "\"")) (ELit (LChar "\""))))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "closesBasic") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arrayCloses" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "arrayCloses" (PWild (PList)) (EVar "False"))
(DFunDef false "arrayCloses" ((PVar "depth") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EVar "arrayCloses") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "]"))) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EApp (EApp (EVar "arrayCloses") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EApp (EApp (EVar "afterQuote") (ELit (LChar "\""))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EApp (EApp (EVar "afterQuote") (ELit (LChar "'"))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "afterQuote" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "afterQuote" (PWild (PList)) (EListLit))
(DFunDef false "afterQuote" ((PVar "quote") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (EVar "quote")) (EVar "rest") (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "==" (EVar "quote") (ELit (LChar "\"")))) (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "readManifestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ManifestLine"))))))
(DFunDef false "readManifestAt" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Some") (EApp (EVar "readManifestText") (EVar "src"))))) (EVar "None")))))
(DTypeSig true "packageName" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageName" ((PVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "package.name"))) (EVar "doc")))
(DTypeSig true "packageVersion" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageVersion" ((PVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "package.version"))) (EVar "doc")))
(DTypeSig true "packageEntry" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageEntry" ((PVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "package.entry"))) (EVar "doc")))
(DTypeSig true "workspaceMembers" (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "workspaceMembers" ((PVar "doc")) (EApp (EApp (EVar "getArray") (ELit (LString "workspace.members"))) (EVar "doc")))
(DTypeSig true "targetProfile" (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "targetProfile" ((PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "kv")) (EApp (EApp (EVar "startsWith") (ELit (LString "target."))) (EApp (EVar "fst") (EVar "kv"))))) (EVar "kvs")) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PVar "stated") () (EMatch (EApp (EApp (EVar "L.lookup") (ELit (LString "target.profile"))) (EVar "stated")) (arm (PCon "Some" (PCon "TString" (PVar "p"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "p")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "`profile` is not a string; write a profile name, such as `profile = \"wasmgc/node\"`")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"))))))))
(DTypeSig true "statesTargetSection" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "statesTargetSection" ((PVar "text")) (EApp (EApp (EDictApp "any") (ELam ((PVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "[target"))) (EApp (EVar "trimAscii") (EVar "l"))))) (EApp (EVar "lines") (EVar "text"))))
(DTypeSig false "okDoc" (TyFun (TyCon "String") (TyCon "Toml")))
(DFunDef false "okDoc" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "stringConcat") (EListLit (ELit (LString "manifest doctest fixture failed to parse: ")) (EVar "e")))))))
