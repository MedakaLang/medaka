# META
source_lines=680
stages=DESUGAR,MARK
# SOURCE
-- The packages of one load and what each may import.
--
-- A load starts at an entry file and a list of search roots, the stdlib root
-- last.  The entry's package is the directory of the nearest `medaka.toml`
-- above the entry; its search roots are every root but the last (or the one
-- root, when there is only one).  Each `[dependencies]` line names a package by
-- a directory, and the graph is every package reachable through those lines.
-- The rules it enforces:
--
--   * A module's imports resolve against its own package alone: the package's
--     declared dependency names, then its search roots, then the stdlib.
--     Nothing is inherited from the module that imported it.
--   * In one load a dependency name means one directory.  Two packages that
--     require one name at two directories are rejected, unless the entry's
--     manifest declares that name too: its choice then holds for every package.
--   * An import whose first segment is a declared name resolves in that
--     package or fails.  A declared name that is also a top-level module or
--     directory of the declaring package, of the root package (the directory
--     of the entry's manifest) or of the stdlib is rejected.
--   * Every declared directory exists.
--
-- Reading the disk (`readFacts`) is kept apart from deciding (`decide`), so
-- the decision is a function of what was read and not of the order it was read
-- in.  Faults are returned as data; the loader words them.

import support.path.{dirOf}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
}
import string as Str
import support.util.{joinWith, reverseL, splitNl, startsWith, sortUniqS}

-- ── the manifest scanner ─────────────────────────────────────────────────────

-- One `name = "path"` line of a `[dependencies]` section.
public export data DepLine = DepLine {
  dlManifest : String,
  dlLine : Int,
  dlName : String,
  dlPath : String,
  dlRoot : String,
} deriving (Eq, Debug)

-- The nearest directory at or above [cur] holding a `medaka.toml`.
export
findManifestDir : String -> <IO> Option String
findManifestDir cur =
  if fileExists (stringConcat [cur, "/medaka.toml"]) then
    Some cur
  else
    let p = dirOf cur
    if p == cur || stringLength p == 0 then None else findManifestDir p

manifestPath : String -> String
manifestPath dir = stringConcat [dir, "/medaka.toml"]

-- [f] of the text of `<dir>/medaka.toml`, or [none] when there is no manifest or
-- it cannot be read.
withManifest : String -> a -> (String -> a) -> <IO> a
withManifest dir none f =
  let tomlPath = manifestPath dir
  if fileExists tomlPath then match readFile tomlPath
    Err _ => none
    Ok src => f src
  else
    none

-- The `[dependencies]` lines of `<dir>/medaka.toml`, or [] when there is none.
export
readDepLines : String -> <IO> List DepLine
readDepLines dir = withManifest dir [] (depLinesOf dir)

-- The `[dependencies]` lines of a manifest's text [src], whose directory is
-- [dir].  A `#` comment, on its own line or after a value, is ignored; a
-- quoted value ends at its closing quote.
depLinesOf : String -> String -> List DepLine
depLinesOf dir src = scanDeps dir (manifestPath dir) (splitNl src)

-- The `name` of `<dir>/medaka.toml`'s `[package]` section, if it has one.  A
-- scanner like `readDepLines`, not `support.manifest.packageName`: this module
-- may not import `toml`, which would join the closure of every loader import.
export
readPackageName : String -> <IO> Option String
readPackageName dir = withManifest dir None (src => packageNameOf (splitNl src))

packageNameOf : List String -> Option String
packageNameOf srcLines = go False srcLines
  where
    go _ [] = None
    go inPackage (line :: rest) =
      let code = codeOf line
      if startsWith "[" code then
        go (code == "[package]") rest
      else if inPackage && keyBeforeEq code == "name" then
        Some (depValue (Str.trimAscii line))
      else
        go inPackage rest

scanDeps : String -> String -> List String -> List DepLine
scanDeps dir manifest srcLines = go False 1 srcLines
  where
    go _ _ [] = []
    go inDeps n (line :: rest) =
      let t = Str.trimAscii line
      let code = codeOf line
      if startsWith "[" code then
        go (code == "[dependencies]") (n + 1) rest
      else if not inDeps || code == "" then
        go inDeps (n + 1) rest
      else
        let k = keyBeforeEq code
        if k == "" then
          go inDeps (n + 1) rest
        else
          let written = depValue t
          DepLine {
              dlManifest = manifest,
              dlLine = n,
              dlName = k,
              dlPath = written,
              dlRoot = joinPathL dir written,
            }
            :: go inDeps (n + 1) rest

-- A manifest line without its surrounding whitespace and its `#` comment.
codeOf : String -> String
codeOf line = line |> Str.trimAscii |> beforeComment |> Str.trimAscii

-- The text before the first `#`.
beforeComment : String -> String
beforeComment t = match stringIndexOf "#" t
  Some i => stringSlice 0 i t
  None => t

-- A dependency value: the text of a quoted string up to its closing quote, or
-- an unquoted value up to a comment.
depValue : String -> String
depValue t =
  let raw = rawValAfterEq t
  let n = stringLength raw
  if startsWith "\"" raw then match stringIndexOf "\"" (stringSlice 1 n raw)
    Some i => stringSlice 1 (i + 1) raw
    None => unquote raw
  else
    Str.trimAscii (beforeComment raw)

-- Surrounding ASCII double quotes stripped from a trimmed value, if present.
export
unquote : String -> String
unquote s =
  let n = stringLength s
  if n >= 2 && stringSlice 0 1 s == "\"" && stringSlice (n - 1) n s == "\"" then
    stringSlice 1 (n - 1) s
  else
    s

-- The trimmed text before the first `=`; "" if there is no `=`.
export
keyBeforeEq : String -> String
keyBeforeEq line = match stringIndexOf "=" line
  Some i => Str.trimAscii (stringSlice 0 i line)
  None => ""

-- The trimmed and unquoted text after the first `=`; "" if there is no `=`.
export
valAfterEq : String -> String
valAfterEq line = unquote (rawValAfterEq line)

-- The trimmed but still quoted text after the first `=`.  A scanner that reads
-- a boolean needs this form, so that a quoted string cannot pass for one.
export
rawValAfterEq : String -> String
rawValAfterEq line = match stringIndexOf "=" line
  Some i => Str.trimAscii (stringSlice (i + 1) (stringLength line) line)
  None => ""

-- A manifest path joined onto its manifest's directory [root].  An absolute
-- path is kept; `..` is left for the operating system to resolve.
-- `rule-stdlib-reimpl` matches on the declared signature alone, which
-- `path.joinPath` shares; that one appends an absolute [p] under [root].
export
joinPathL : String -> String -> String
-- lint-disable-next-line rule-stdlib-reimpl
joinPathL root p =
  if startsWith "/" p then
    p
  else if root == "" then
    p
  else
    stringConcat [root, "/", p]

-- ── faults ───────────────────────────────────────────────────────────────────

-- Whose top-level module or directory a dependency name is also the name of.
-- The root package's modules are, like the stdlib's, known by unprefixed ids,
-- so a name any package declares must not be one of theirs.
public export data ShadowOwner =
  | DeclaringPackage
  | RootPackage
  | StdlibPackage
  deriving (Eq, Debug)

-- Whether what a dependency name shadows is a `.mdk` file or a directory.
public export data ShadowKind =
  | ShadowModule
  | ShadowDirectory
  deriving (Eq, Debug)

-- A top-level module file or directory that a dependency name is also the name
-- of: `shOwner` says whose, `shKind` which of the two it is, `shPath` where it
-- is.
public export data Shadowed = Shadowed {
  shOwner : ShadowOwner,
  shKind : ShadowKind,
  shPath : String,
} deriving (Eq, Debug)

-- What makes a load's packages invalid.  `TwoRoots` carries two lines that
-- require one name at two directories; `ShadowingName` a line whose name is
-- also the module file or directory it carries; `MissingDirectory` a line whose
-- directory does not exist.
public export data PackageError =
  | TwoRoots DepLine DepLine
  | ShadowingName DepLine Shadowed
  | MissingDirectory DepLine
  deriving (Eq, Debug)

-- ── what the disk says ───────────────────────────────────────────────────────

-- One dependency line, with its directory's canonical spelling, whether that
-- directory exists, and the module or directory its name shadows.
data LineFact = LineFact {
  lfLine : DepLine,
  lfCanon : String,
  lfExists : Bool,
  lfShadows : Option Shadowed,
} deriving (Eq, Debug)

-- Everything the graph is decided from.  `fCanon` holds the canonical spelling
-- of each load root; `fPackages` holds the dependency lines, in manifest order,
-- of every package any line names, keyed by its canonical directory, the entry's
-- package under `fRootCanon`.
data Facts = Facts {
  fRoots : List String,
  fStdlib : Option String,
  fCanon : OrdMap String,
  fRootCanon : String,
  fPackages : OrdMap (List LineFact),
}

readFacts : String -> List String -> <IO> Facts
readFacts entry roots =
  let stdlib = lastRoot roots
  let entryDir = dirOf entry
  let rootDir = optionOr entryDir (findManifestDir entryDir)
  let rootCanon = canonicalizePath rootDir
  Facts {
    fRoots = roots,
    fStdlib = stdlib,
    fCanon = omFromPairs (map (r => (r, canonicalizePath r)) roots) omEmpty,
    fRootCanon = rootCanon,
    fPackages = readPackages rootDir stdlib [(rootCanon, rootDir)] omEmpty,
  }

-- The stdlib is the last root of a load; every caller orders its roots so.  A
-- single root is both the stdlib and the entry's package.
lastRoot : List String -> Option String
lastRoot roots = match reverseL roots
  r :: _ => Some r
  [] => None

-- The lines of every package reachable through any line from the given
-- (canonical directory, directory) pairs, each package read once.  [rootDir]
-- is the root package's directory.
readPackages : String ->
  Option String ->
  List (String, String) ->
  OrdMap (List LineFact) ->
  <IO> OrdMap (List LineFact)
readPackages rootDir stdlib pending0 seen0 = go pending0 seen0
  where
    go [] seen = seen
    go ((c, dir) :: rest) seen =
      if omHasKey c seen then
        go rest seen
      else
        let lines = map (lineFact dir rootDir stdlib) (readDepLines dir)
        go (lineTargets lines ++ rest) (omInsert c lines seen)

lineFact : String -> String -> Option String -> DepLine -> <IO> LineFact
lineFact dir rootDir stdlib l = LineFact {
  lfLine = l,
  lfCanon = canonicalizePath l.dlRoot,
  lfExists = fileExists l.dlRoot,
  lfShadows = shadowedBy dir rootDir stdlib l.dlName,
}

lineTargets : List LineFact -> List (String, String)
lineTargets [] = []
lineTargets (lf :: rest) =
  if lf.lfExists then
    (lf.lfCanon, lf.lfLine.dlRoot) :: lineTargets rest
  else
    lineTargets rest

-- The top-level module or directory named [name] in the declaring package's
-- directory [dir], else in the root package's directory [rootDir], else in the
-- stdlib.
shadowedBy : String -> String -> Option String -> String -> <IO> Option Shadowed
shadowedBy dir rootDir stdlib name =
  firstEntry
    name
    ([(DeclaringPackage, dir), (RootPackage, rootDir)]
      ++ map (s => (StdlibPackage, s)) (toList stdlib))

-- The first of the (owner, directory) pairs whose directory has a top-level
-- entry [name]; a directory of "" has none.  A `match` and not `orElse`: each
-- later directory is read from the disk only when the earlier ones have no
-- such entry, and `orElse` would read them all.
firstEntry : String -> List (ShadowOwner, String) -> <IO> Option Shadowed
firstEntry _ [] = None
firstEntry name ((owner, dir) :: rest) =
  let found = if dir == "" then None else topLevelEntry owner dir name
  match found
    Some p => Some p
    None => firstEntry name rest

topLevelEntry : ShadowOwner -> String -> String -> <IO> Option Shadowed
topLevelEntry owner dir name =
  let file = "\{dir}/\{name}.mdk"
  let sub = "\{dir}/\{name}"
  if fileExists file then
    Some Shadowed { shOwner = owner, shKind = ShadowModule, shPath = file }
  else match listDir sub
    Ok _ =>
      Some Shadowed { shOwner = owner, shKind = ShadowDirectory, shPath = sub }
    Err _ => None

-- ── the graph ────────────────────────────────────────────────────────────────

-- The packages of one load.  `pgEntryCanon` is the set of the entry package's
-- canonical roots; `pgPackages` maps each other package's canonical directory to
-- its declared names; `pgCanon` the canonical spelling of every root the graph
-- hands out.
export data PackageGraph = PackageGraph {
  pgRoots : List String,
  pgStdlib : Option String,
  pgStdlibCanon : Option String,
  pgEntryCanon : OrdMap Unit,
  pgEntryNames : OrdMap String,
  pgPackages : OrdMap (OrdMap String),
  pgCanon : OrdMap String,
  pgRootNames : OrdMap String,
  pgDeclarers : OrdMap DepLine,
  pgOverrides : List (DepLine, DepLine),
}

-- The packages of the load of [entry] over [roots] (the stdlib root last), or
-- every fault in them.
export
packageGraphOf : String ->
  List String ->
  <IO> Result (List PackageError) PackageGraph
packageGraphOf entry roots = decide (readFacts entry roots)

decide : Facts -> Result (List PackageError) PackageGraph
decide facts =
  let choice = rootChoice facts
  let order = reachOrder facts choice
  let lineErrs = lineErrors facts choice order
  let twoRoots = twoRootErrors facts choice order
  match lineErrs ++ twoRoots
    [] => Ok (graphOf facts choice order)
    errs => Err errs

-- The entry manifest's line for each name it declares; the first line wins.
rootChoice : Facts -> OrdMap LineFact
rootChoice facts =
  omFromFirst
    (map (lf => (lf.lfLine.dlName, lf)) (linesOf facts facts.fRootCanon))

-- The map of [pairs] in which the first pair of a key wins.  `omFromPairs` lets
-- the last win, so the pairs go in reversed.
omFromFirst : List (String, a) -> OrdMap a
omFromFirst pairs = omFromPairs (reverseL pairs) omEmpty

linesOf : Facts -> String -> List LineFact
linesOf facts c = optionOr [] (omLookup c facts.fPackages)

-- The line that decides where [lf] of package [c] points: the entry manifest's
-- line for the same name, when there is one and [c] is not the entry package.
effectiveLine : Facts -> OrdMap LineFact -> String -> LineFact -> LineFact
effectiveLine facts choice c lf =
  if c == facts.fRootCanon then
    lf
  else
    optionOr lf (omLookup lf.lfLine.dlName choice)

-- The packages reachable through effective lines, nearest the entry's package
-- first, each distance in canonical order.  The order depends only on the
-- edges, never on the order lines or packages were read in.
reachOrder : Facts -> OrdMap LineFact -> List String
reachOrder facts choice = go (omFromNames [root] omEmpty) [root]
  where
    root = facts.fRootCanon
    -- [frontier] is one distance, [seen] every package of it and nearer.
    go _ [] = []
    go seen frontier =
      let next =
        newTargets seen (sortUniqS (flatMap (childrenOf facts choice) frontier))
      frontier ++ go (omFromNames next seen) next

childrenOf : Facts -> OrdMap LineFact -> String -> List String
childrenOf facts choice c =
  linesOf facts c
    |> map (effectiveLine facts choice c)
    |> filter (lf => lf.lfExists)
    |> map (lf => lf.lfCanon)

newTargets : OrdMap Unit -> List String -> List String
newTargets seen cs = filter (c => not (omHasKey c seen)) cs

-- Whether [lf] of package [c] was replaced by the entry manifest's line.
replaced : Facts -> OrdMap LineFact -> String -> LineFact -> Bool
replaced facts choice c lf =
  c /= facts.fRootCanon && omHasKey lf.lfLine.dlName choice

-- The faults of single lines, package by package in reach order.
lineErrors : Facts -> OrdMap LineFact -> List String -> List PackageError
lineErrors facts choice order =
  flatMap (c => flatMap (lineFaults facts choice c) (linesOf facts c)) order

lineFaults : Facts -> OrdMap LineFact -> String -> LineFact -> List PackageError
lineFaults facts choice c lf =
  let shadow = match lf.lfShadows
    Some what => [ShadowingName lf.lfLine what]
    None => []
  let missing =
    if lf.lfExists || replaced facts choice c lf then
      []
    else
      [MissingDirectory lf.lfLine]
  shadow ++ missing

-- One fault per name and per directory beyond the first that the name is
-- required at.  The first directory is the least in canonical order, and each
-- directory is represented by its first requiring line in reach order.
twoRootErrors : Facts -> OrdMap LineFact -> List String -> List PackageError
twoRootErrors facts choice order =
  let byName = requirements facts choice order
  flatMap (n => namedTwoRoots (omLookup n byName)) (omKeys byName)

namedTwoRoots : Option (OrdMap LineFact) -> List PackageError
namedTwoRoots None = []
namedTwoRoots (Some byRoot) = match map (r => omLookup r byRoot) (omKeys byRoot)
  (Some first) :: rest => flatMap (twoRootsWith first) rest
  _ => []

twoRootsWith : LineFact -> Option LineFact -> List PackageError
twoRootsWith first (Some other) = [TwoRoots first.lfLine other.lfLine]
twoRootsWith _ None = []

-- name -> canonical directory -> its first requiring line, over the lines that
-- were not replaced and whose directory exists.
requirements : Facts ->
  OrdMap LineFact ->
  List String ->
  OrdMap (OrdMap LineFact)
requirements facts choice order =
  fold
    (acc lf => addRequirement lf acc)
    omEmpty
    (flatMap (standing facts choice) order)

standing : Facts -> OrdMap LineFact -> String -> List LineFact
standing facts choice c =
  filter
    (lf => lf.lfExists && not (replaced facts choice c lf))
    (linesOf facts c)

addRequirement : LineFact ->
  OrdMap (OrdMap LineFact) ->
  OrdMap (OrdMap LineFact)
addRequirement lf acc =
  let name = lf.lfLine.dlName
  let byRoot = optionOr omEmpty (omLookup name acc)
  if omHasKey lf.lfCanon byRoot then
    acc
  else
    omInsert name (omInsert lf.lfCanon lf byRoot) acc

graphOf : Facts -> OrdMap LineFact -> List String -> PackageGraph
graphOf facts choice order =
  let others = filter (/= facts.fRootCanon) order
  let effective =
    flatMap (c => map (effectiveLine facts choice c) (linesOf facts c)) order
  PackageGraph {
    pgRoots = facts.fRoots,
    pgStdlib = facts.fStdlib,
    pgStdlibCanon =
      map (s => optionOr s (omLookup s facts.fCanon)) facts.fStdlib,
    pgEntryCanon =
      omFromNames
        (map
          (r => optionOr r (omLookup r facts.fCanon))
          (entryRoots facts.fRoots))
        omEmpty,
    pgEntryNames = namesOf (linesOf facts facts.fRootCanon),
    pgPackages = packageNames facts choice others,
    pgCanon =
      omFromPairs
        (map (lf => (lf.lfLine.dlRoot, lf.lfCanon)) effective)
        facts.fCanon,
    pgRootNames =
      omFromFirst (map (lf => (lf.lfCanon, lf.lfLine.dlName)) effective),
    pgDeclarers =
      flatMap (linesOf facts) order
        |> map (lf => (lf.lfLine.dlName, lf.lfLine))
        |> omFromFirst,
    pgOverrides = overrides facts choice others,
  }

-- The roots of the entry's package: every root but the stdlib, or the one root.
entryRoots : List String -> List String
entryRoots roots = match reverseL roots
  _ :: rest@(_ :: _) => reverseL rest
  _ => roots

-- A package's declared names, each to the directory its effective line names.
namesOf : List LineFact -> OrdMap String
namesOf lines =
  omFromFirst (map (lf => (lf.lfLine.dlName, lf.lfLine.dlRoot)) lines)

packageNames : Facts -> OrdMap LineFact -> List String -> OrdMap (OrdMap String)
packageNames facts choice cs =
  fold
    (acc c =>
      omInsert
        c
        (namesOf (map (effectiveLine facts choice c) (linesOf facts c)))
        acc)
    omEmpty
    cs

overrides : Facts -> OrdMap LineFact -> List String -> List (DepLine, DepLine)
overrides facts choice others =
  flatMap (c => flatMap (overrideOf facts choice c) (linesOf facts c)) others

overrideOf : Facts ->
  OrdMap LineFact ->
  String ->
  LineFact ->
  List (DepLine, DepLine)
overrideOf facts choice c lf = match omLookup lf.lfLine.dlName choice
  Some chosen =>
    if c /= facts.fRootCanon
      && (chosen.lfCanon /= lf.lfCanon || not lf.lfExists) then
      [(lf.lfLine, chosen.lfLine)]
    else
      []
  None => []

-- The dependency name a package directory is known by in this load: the name
-- nearest the entry's manifest, and the first of a manifest's names for it.
export
rootName : PackageGraph -> String -> Option String
rootName g root = omLookup (canonOf g root) g.pgRootNames

-- The requirements the entry manifest replaced: each package's line, then the
-- entry manifest's line that holds instead.
export
rootOverrides : PackageGraph -> List (DepLine, DepLine)
rootOverrides g = g.pgOverrides

canonOf : PackageGraph -> String -> String
canonOf g root = optionOr root (omLookup root g.pgCanon)

-- ── contexts and resolution ──────────────────────────────────────────────────

-- What one package's modules may import: its search roots, the stdlib last,
-- and its declared names, each to its directory.  `pcDeclarers` names, for
-- each dependency name of the load, a line that declares it.
export data PackageCtx = PackageCtx {
  pcRoots : List String,
  pcNames : OrdMap String,
  pcDeclarers : OrdMap DepLine,
}

-- The context of the package that owns [root], the root a module was found
-- under.  The entry's package searches [root] first, then the load's roots in
-- their order: a module's own imports resolve against its own root first, so
-- a user file named `list.mdk` beside the entry cannot stand in for the
-- stdlib's `list` inside the stdlib, and the load's order, stdlib last, is
-- kept behind it.  The stdlib's modules see the stdlib alone; a dependency's
-- see its own directory, then the stdlib.
export
contextOf : PackageGraph -> String -> PackageCtx
contextOf g root =
  let c = canonOf g root
  let entryCtx = PackageCtx {
    pcRoots = g.pgRoots,
    pcNames = g.pgEntryNames,
    pcDeclarers = g.pgDeclarers,
  }
  if omHasKey c g.pgEntryCanon then
    { entryCtx | pcRoots = ownRootFirst root g.pgRoots }
  else if Some c == g.pgStdlibCanon then
    { entryCtx |
      pcRoots = ownRootFirst root (toList g.pgStdlib),
      pcNames = omEmpty,
    }
  else match omLookup c g.pgPackages
    Some names => { entryCtx |
      pcRoots = ownRootFirst root (toList g.pgStdlib),
      pcNames = names,
    }
    None => entryCtx

-- [root] ahead of [roots], unless it already leads them.  Its later place in
-- [roots] is kept, because a module id is measured from the last root that
-- contains the file.
ownRootFirst : String -> List String -> List String
ownRootFirst root [] = [root]
ownRootFirst root (r :: rs) = if r == root then r :: rs else root :: r :: rs

-- The context of one project's own declared list [deps] over [roots].
export
declaredContext : List (String, String) -> List String -> PackageCtx
declaredContext deps roots = PackageCtx {
  pcRoots = roots,
  pcNames = omFromFirst deps,
  pcDeclarers = omEmpty,
}

-- What an import resolved to: a file and the root it was found under; a
-- declared package that has no such module (its name and directory); a name
-- that another package of the load declares and the importing package does
-- not (that package's line); nothing at all.
public export data ImportTarget =
  | Found String String
  | NotInPackage String String
  | Undeclared DepLine
  | NotFound
  deriving (Eq, Debug)

-- Resolve the import [modId] from [ctx].  A first segment that the package
-- declares resolves inside that package or not at all.
export
resolveImport : PackageCtx -> String -> <IO> ImportTarget
resolveImport ctx modId = match Str.split "." modId
  [] => NotFound
  seg0 :: rest => match omLookup seg0 ctx.pcNames
    Some root => inPackage seg0 root rest
    None => match firstUnder ctx.pcRoots modId
      Some found => found
      None => match omLookup seg0 ctx.pcDeclarers
        Some l => Undeclared l
        None => NotFound

inPackage : String -> String -> List String -> <IO> ImportTarget
inPackage name root [] = NotInPackage name root
inPackage name root segs =
  let path = modulePath root segs
  if fileExists path then Found path root else NotInPackage name root

firstUnder : List String -> String -> <IO> Option ImportTarget
firstUnder [] _ = None
firstUnder (r :: rs) modId =
  let path = modulePath r (Str.split "." modId)
  if fileExists path then Some (Found path r) else firstUnder rs modId

modulePath : String -> List String -> String
modulePath root segs = stringConcat [root, "/", joinWith "/" segs, ".mdk"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "splitNl" false) (mem "startsWith" false) (mem "sortUniqS" false))))
(DData Public "DepLine" () ((variant "DepLine" (ConNamed (field "dlManifest" (TyCon "String")) (field "dlLine" (TyCon "Int")) (field "dlName" (TyCon "String")) (field "dlPath" (TyCon "String")) (field "dlRoot" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "DepLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlRoot" (PVar "$der$a4"))) false) (PRec "DepLine" ((rf "dlManifest" (PVar "$der$b0")) (rf "dlLine" (PVar "$der$b1")) (rf "dlName" (PVar "$der$b2")) (rf "dlPath" (PVar "$der$b3")) (rf "dlRoot" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "DepLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlRoot" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DepLine {")) (ELit (LString " dlManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dlLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dlName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", dlPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", dlRoot = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig true "findManifestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findManifestDir" ((PVar "cur")) (EIf (EApp (EVar "fileExists") (EApp (EVar "stringConcat") (EListLit (EVar "cur") (ELit (LString "/medaka.toml"))))) (EApp (EVar "Some") (EVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "dirOf") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (EVar "cur")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "findManifestDir") (EVar "p")))))))
(DTypeSig false "manifestPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "manifestPath" ((PVar "dir")) (EApp (EVar "stringConcat") (EListLit (EVar "dir") (ELit (LString "/medaka.toml")))))
(DTypeSig false "withManifest" (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "withManifest" ((PVar "dir") (PVar "none") (PVar "f")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "manifestPath") (EVar "dir"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "none")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "f") (EVar "src")))) (EVar "none")))))
(DTypeSig true "readDepLines" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "readDepLines" ((PVar "dir")) (EApp (EApp (EApp (EVar "withManifest") (EVar "dir")) (EListLit)) (EApp (EVar "depLinesOf") (EVar "dir"))))
(DTypeSig false "depLinesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "depLinesOf" ((PVar "dir") (PVar "src")) (EApp (EApp (EApp (EVar "scanDeps") (EVar "dir")) (EApp (EVar "manifestPath") (EVar "dir"))) (EApp (EVar "splitNl") (EVar "src"))))
(DTypeSig true "readPackageName" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readPackageName" ((PVar "dir")) (EApp (EApp (EApp (EVar "withManifest") (EVar "dir")) (EVar "None")) (ELam ((PVar "src")) (EApp (EVar "packageNameOf") (EApp (EVar "splitNl") (EVar "src"))))))
(DTypeSig false "packageNameOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageNameOf" ((PVar "srcLines")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "inPackage") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "code") (EApp (EVar "codeOf") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "code")) (EApp (EApp (EVar "go") (EBinOp "==" (EVar "code") (ELit (LString "[package]")))) (EVar "rest")) (EIf (EBinOp "&&" (EVar "inPackage") (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "code")) (ELit (LString "name")))) (EApp (EVar "Some") (EApp (EVar "depValue") (EApp (EVar "Str.trimAscii") (EVar "line")))) (EApp (EApp (EVar "go") (EVar "inPackage")) (EVar "rest"))))))))) (EApp (EApp (EVar "go") (EVar "False")) (EVar "srcLines"))))
(DTypeSig false "scanDeps" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DepLine"))))))
(DFunDef false "scanDeps" ((PVar "dir") (PVar "manifest") (PVar "srcLines")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "inDeps") (PVar "n") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "code") (EApp (EVar "codeOf") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "code")) (EApp (EApp (EApp (EVar "go") (EBinOp "==" (EVar "code") (ELit (LString "[dependencies]")))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EIf (EBinOp "||" (EApp (EVar "not") (EVar "inDeps")) (EBinOp "==" (EVar "code") (ELit (LString "")))) (EApp (EApp (EApp (EVar "go") (EVar "inDeps")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "keyBeforeEq") (EVar "code"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EApp (EVar "go") (EVar "inDeps")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "depValue") (EVar "t"))) (DoExpr (EBinOp "::" (ERecordCreate "DepLine" ((fa "dlManifest" (EVar "manifest")) (fa "dlLine" (EVar "n")) (fa "dlName" (EVar "k")) (fa "dlPath" (EVar "written")) (fa "dlRoot" (EApp (EApp (EVar "joinPathL") (EVar "dir")) (EVar "written"))))) (EApp (EApp (EApp (EVar "go") (EVar "inDeps")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "False")) (ELit (LInt 1))) (EVar "srcLines"))))
(DTypeSig false "codeOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "codeOf" ((PVar "line")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "line") (EVar "Str.trimAscii")) (EVar "beforeComment")) (EVar "Str.trimAscii")))
(DTypeSig false "beforeComment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "beforeComment" ((PVar "t")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "#"))) (EVar "t")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "t"))) (arm (PCon "None") () (EVar "t"))))
(DTypeSig false "depValue" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "depValue" ((PVar "t")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawValAfterEq") (EVar "t"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "raw"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "raw")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EVar "n")) (EVar "raw"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "raw"))) (arm (PCon "None") () (EApp (EVar "unquote") (EVar "raw")))) (EApp (EVar "Str.trimAscii") (EApp (EVar "beforeComment") (EVar "raw")))))))
(DTypeSig true "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "keyBeforeEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyBeforeEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "valAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valAfterEq" ((PVar "line")) (EApp (EVar "unquote") (EApp (EVar "rawValAfterEq") (EVar "line"))))
(DTypeSig true "rawValAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rawValAfterEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "joinPathL" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPathL" ((PVar "root") (PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EVar "p") (EIf (EBinOp "==" (EVar "root") (ELit (LString ""))) (EVar "p") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EVar "p"))))))
(DData Public "ShadowOwner" () ((variant "DeclaringPackage" (ConPos)) (variant "RootPackage" (ConPos)) (variant "StdlibPackage" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowOwner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclaringPackage") (PCon "DeclaringPackage")) () (EVar "True")) (arm (PTuple (PCon "RootPackage") (PCon "RootPackage")) () (EVar "True")) (arm (PTuple (PCon "StdlibPackage") (PCon "StdlibPackage")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowOwner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeclaringPackage") () (ELit (LString "DeclaringPackage"))) (arm (PCon "RootPackage") () (ELit (LString "RootPackage"))) (arm (PCon "StdlibPackage") () (ELit (LString "StdlibPackage")))))))
(DData Public "ShadowKind" () ((variant "ShadowModule" (ConPos)) (variant "ShadowDirectory" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ShadowModule") (PCon "ShadowModule")) () (EVar "True")) (arm (PTuple (PCon "ShadowDirectory") (PCon "ShadowDirectory")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ShadowModule") () (ELit (LString "ShadowModule"))) (arm (PCon "ShadowDirectory") () (ELit (LString "ShadowDirectory")))))))
(DData Public "Shadowed" () ((variant "Shadowed" (ConNamed (field "shOwner" (TyCon "ShadowOwner")) (field "shKind" (TyCon "ShadowKind")) (field "shPath" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Shadowed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) (PRec "Shadowed" ((rf "shOwner" (PVar "$der$b0")) (rf "shKind" (PVar "$der$b1")) (rf "shPath" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Shadowed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Shadowed {")) (ELit (LString " shOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", shKind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", shPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "PackageError" () ((variant "TwoRoots" (ConPos (TyCon "DepLine") (TyCon "DepLine"))) (variant "ShadowingName" (ConPos (TyCon "DepLine") (TyCon "Shadowed"))) (variant "MissingDirectory" (ConPos (TyCon "DepLine")))) ())
(DImpl true "Eq" ((TyCon "PackageError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TwoRoots" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ShadowingName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MissingDirectory" (PVar "$der$a0")) (PCon "MissingDirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwoRoots ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShadowingName ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MissingDirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingDirectory ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LineFact" () ((variant "LineFact" (ConNamed (field "lfLine" (TyCon "DepLine")) (field "lfCanon" (TyCon "String")) (field "lfExists" (TyCon "Bool")) (field "lfShadows" (TyApp (TyCon "Option") (TyCon "Shadowed")))))) ())
(DImpl true "Eq" ((TyCon "LineFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfExists" (PVar "$der$a2")) (rf "lfShadows" (PVar "$der$a3"))) false) (PRec "LineFact" ((rf "lfLine" (PVar "$der$b0")) (rf "lfCanon" (PVar "$der$b1")) (rf "lfExists" (PVar "$der$b2")) (rf "lfShadows" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "LineFact")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfExists" (PVar "$der$a2")) (rf "lfShadows" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LineFact {")) (ELit (LString " lfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lfCanon = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", lfExists = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", lfShadows = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Private "Facts" () ((variant "Facts" (ConNamed (field "fRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "fStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "fCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fRootCanon" (TyCon "String")) (field "fPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact"))))))) ())
(DTypeSig false "readFacts" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Facts")))))
(DFunDef false "readFacts" ((PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "lastRoot") (EVar "roots"))) (DoLet false false (PVar "entryDir") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOr") (EVar "entryDir")) (EApp (EVar "findManifestDir") (EVar "entryDir")))) (DoLet false false (PVar "rootCanon") (EApp (EVar "canonicalizePath") (EVar "rootDir"))) (DoExpr (ERecordCreate "Facts" ((fa "fRoots" (EVar "roots")) (fa "fStdlib" (EVar "stdlib")) (fa "fCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EVar "canonicalizePath") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (fa "fRootCanon" (EVar "rootCanon")) (fa "fPackages" (EApp (EApp (EApp (EApp (EVar "readPackages") (EVar "rootDir")) (EVar "stdlib")) (EListLit (ETuple (EVar "rootCanon") (EVar "rootDir")))) (EVar "omEmpty"))))))))
(DTypeSig false "lastRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastRoot" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EVar "r"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "readPackages" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact"))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact")))))))))
(DFunDef false "readPackages" ((PVar "rootDir") (PVar "stdlib") (PVar "pending0") (PVar "seen0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EVar "seen")) (clause ((PCons (PTuple (PVar "c") (PVar "dir")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "lineFact") (EVar "dir")) (EVar "rootDir")) (EVar "stdlib"))) (EApp (EVar "readDepLines") (EVar "dir")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "lineTargets") (EVar "lines")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "lines")) (EVar "seen"))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "seen0"))))
(DTypeSig false "lineFact" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "LineFact")))))))
(DFunDef false "lineFact" ((PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "l")) (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EApp (EVar "canonicalizePath") (EFieldAccess (EVar "l") "dlRoot"))) (fa "lfExists" (EApp (EVar "fileExists") (EFieldAccess (EVar "l") "dlRoot"))) (fa "lfShadows" (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EFieldAccess (EVar "l") "dlName"))))))
(DTypeSig false "lineTargets" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "lineTargets" ((PList)) (EListLit))
(DFunDef false "lineTargets" ((PCons (PVar "lf") (PVar "rest"))) (EIf (EFieldAccess (EVar "lf") "lfExists") (EBinOp "::" (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")) (EApp (EVar "lineTargets") (EVar "rest"))) (EApp (EVar "lineTargets") (EVar "rest"))))
(DTypeSig false "shadowedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed"))))))))
(DFunDef false "shadowedBy" ((PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "name")) (EApp (EApp (EVar "firstEntry") (EVar "name")) (EBinOp "++" (EListLit (ETuple (EVar "DeclaringPackage") (EVar "dir")) (ETuple (EVar "RootPackage") (EVar "rootDir"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "StdlibPackage") (EVar "s")))) (EApp (EVar "toList") (EVar "stdlib"))))))
(DTypeSig false "firstEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ShadowOwner") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed"))))))
(DFunDef false "firstEntry" (PWild (PList)) (EVar "None"))
(DFunDef false "firstEntry" ((PVar "name") (PCons (PTuple (PVar "owner") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "found") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EApp (EVar "topLevelEntry") (EVar "owner")) (EVar "dir")) (EVar "name")))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EVar "p"))) (arm (PCon "None") () (EApp (EApp (EVar "firstEntry") (EVar "name")) (EVar "rest")))))))
(DTypeSig false "topLevelEntry" (TyFun (TyCon "ShadowOwner") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed")))))))
(DFunDef false "topLevelEntry" ((PVar "owner") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdk")))) (DoLet false false (PVar "sub") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowModule")) (fa "shPath" (EVar "file"))))) (EMatch (EApp (EVar "listDir") (EVar "sub")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowDirectory")) (fa "shPath" (EVar "sub")))))) (arm (PCon "Err" PWild) () (EVar "None")))))))
(DData Abstract "PackageGraph" () ((variant "PackageGraph" (ConNamed (field "pgRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pgStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgStdlibCanon" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgEntryCanon" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pgEntryNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "pgCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgRootNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine"))) (field "pgOverrides" (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine"))))))) ())
(DTypeSig true "packageGraphOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))))
(DFunDef false "packageGraphOf" ((PVar "entry") (PVar "roots")) (EApp (EVar "decide") (EApp (EApp (EVar "readFacts") (EVar "entry")) (EVar "roots"))))
(DTypeSig false "decide" (TyFun (TyCon "Facts") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))
(DFunDef false "decide" ((PVar "facts")) (EBlock (DoLet false false (PVar "choice") (EApp (EVar "rootChoice") (EVar "facts"))) (DoLet false false (PVar "order") (EApp (EApp (EVar "reachOrder") (EVar "facts")) (EVar "choice"))) (DoLet false false (PVar "lineErrs") (EApp (EApp (EApp (EVar "lineErrors") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoLet false false (PVar "twoRoots") (EApp (EApp (EApp (EVar "twoRootErrors") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoExpr (EMatch (EBinOp "++" (EVar "lineErrs") (EVar "twoRoots")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "graphOf") (EVar "facts")) (EVar "choice")) (EVar "order")))) (arm (PVar "errs") () (EApp (EVar "Err") (EVar "errs")))))))
(DTypeSig false "rootChoice" (TyFun (TyCon "Facts") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))
(DFunDef false "rootChoice" ((PVar "facts")) (EApp (EVar "omFromFirst") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EVar "lf")))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))))
(DTypeSig false "omFromFirst" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "omFromFirst" ((PVar "pairs")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "omEmpty")))
(DTypeSig false "linesOf" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact")))))
(DFunDef false "linesOf" ((PVar "facts") (PVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fPackages"))))
(DTypeSig false "effectiveLine" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "LineFact"))))))
(DFunDef false "effectiveLine" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EIf (EBinOp "==" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EVar "lf") (EApp (EApp (EVar "optionOr") (EVar "lf")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")))))
(DTypeSig false "reachOrder" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachOrder" ((PVar "facts") (PVar "choice")) (ELetGroup ((lgb "root" (clause () (EFieldAccess (EVar "facts") "fRootCanon"))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PVar "frontier")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "newTargets") (EVar "seen")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "childrenOf") (EVar "facts")) (EVar "choice"))) (EVar "frontier"))))) (DoExpr (EBinOp "++" (EVar "frontier") (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EVar "next")) (EVar "seen"))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "root"))) (EVar "omEmpty"))) (EListLit (EVar "root")))))
(DTypeSig false "childrenOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "childrenOf" ((PVar "facts") (PVar "choice") (PVar "c")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c")) (EApp (EVar "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c")))) (EApp (EVar "filter") (ELam ((PVar "lf")) (EFieldAccess (EVar "lf") "lfExists")))) (EApp (EVar "map") (ELam ((PVar "lf")) (EFieldAccess (EVar "lf") "lfCanon")))))
(DTypeSig false "newTargets" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newTargets" ((PVar "seen") (PVar "cs")) (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen"))))) (EVar "cs")))
(DTypeSig false "replaced" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "Bool"))))))
(DFunDef false "replaced" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice"))))
(DTypeSig false "lineErrors" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PackageError"))))))
(DFunDef false "lineErrors" ((PVar "facts") (PVar "choice") (PVar "order")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "lineFaults") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "order")))
(DTypeSig false "lineFaults" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "lineFaults" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EBlock (DoLet false false (PVar "shadow") (EMatch (EFieldAccess (EVar "lf") "lfShadows") (arm (PCon "Some" (PVar "what")) () (EListLit (EApp (EApp (EVar "ShadowingName") (EFieldAccess (EVar "lf") "lfLine")) (EVar "what")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "missing") (EIf (EBinOp "||" (EFieldAccess (EVar "lf") "lfExists") (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf"))) (EListLit) (EListLit (EApp (EVar "MissingDirectory") (EFieldAccess (EVar "lf") "lfLine"))))) (DoExpr (EBinOp "++" (EVar "shadow") (EVar "missing")))))
(DTypeSig false "twoRootErrors" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PackageError"))))))
(DFunDef false "twoRootErrors" ((PVar "facts") (PVar "choice") (PVar "order")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "requirements") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EVar "namedTwoRoots") (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))) (EApp (EVar "omKeys") (EVar "byName"))))))
(DTypeSig false "namedTwoRoots" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "List") (TyCon "PackageError"))))
(DFunDef false "namedTwoRoots" ((PCon "None")) (EListLit))
(DFunDef false "namedTwoRoots" ((PCon "Some" (PVar "byRoot"))) (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EVar "byRoot")))) (EApp (EVar "omKeys") (EVar "byRoot"))) (arm (PCons (PCon "Some" (PVar "first")) (PVar "rest")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "twoRootsWith") (EVar "first"))) (EVar "rest"))) (arm PWild () (EListLit))))
(DTypeSig false "twoRootsWith" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "Option") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "PackageError")))))
(DFunDef false "twoRootsWith" ((PVar "first") (PCon "Some" (PVar "other"))) (EListLit (EApp (EApp (EVar "TwoRoots") (EFieldAccess (EVar "first") "lfLine")) (EFieldAccess (EVar "other") "lfLine"))))
(DFunDef false "twoRootsWith" (PWild (PCon "None")) (EListLit))
(DTypeSig false "requirements" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact")))))))
(DFunDef false "requirements" ((PVar "facts") (PVar "choice") (PVar "order")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "lf")) (EApp (EApp (EVar "addRequirement") (EVar "lf")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "standing") (EVar "facts")) (EVar "choice"))) (EVar "order"))))
(DTypeSig false "standing" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact"))))))
(DFunDef false "standing" ((PVar "facts") (PVar "choice") (PVar "c")) (EApp (EApp (EVar "filter") (ELam ((PVar "lf")) (EBinOp "&&" (EFieldAccess (EVar "lf") "lfExists") (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf")))))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))
(DTypeSig false "addRequirement" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))))
(DFunDef false "addRequirement" ((PVar "lf") (PVar "acc")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (DoLet false false (PVar "byRoot") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "byRoot")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "lf")) (EVar "byRoot"))) (EVar "acc"))))))
(DTypeSig false "graphOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "PackageGraph")))))
(DFunDef false "graphOf" ((PVar "facts") (PVar "choice") (PVar "order")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "facts") "fRootCanon")))) (EVar "order"))) (DoLet false false (PVar "effective") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "order"))) (DoExpr (ERecordCreate "PackageGraph" ((fa "pgRoots" (EFieldAccess (EVar "facts") "fRoots")) (fa "pgStdlib" (EFieldAccess (EVar "facts") "fStdlib")) (fa "pgStdlibCanon" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "omLookup") (EVar "s")) (EFieldAccess (EVar "facts") "fCanon"))))) (EFieldAccess (EVar "facts") "fStdlib"))) (fa "pgEntryCanon" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "optionOr") (EVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EFieldAccess (EVar "facts") "fCanon"))))) (EApp (EVar "entryRoots") (EFieldAccess (EVar "facts") "fRoots")))) (EVar "omEmpty"))) (fa "pgEntryNames" (EApp (EVar "namesOf") (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))) (fa "pgPackages" (EApp (EApp (EApp (EVar "packageNames") (EVar "facts")) (EVar "choice")) (EVar "others"))) (fa "pgCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot") (EFieldAccess (EVar "lf") "lfCanon")))) (EVar "effective"))) (EFieldAccess (EVar "facts") "fCanon"))) (fa "pgRootNames" (EApp (EVar "omFromFirst") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")))) (EVar "effective")))) (fa "pgDeclarers" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "flatMap") (EApp (EVar "linesOf") (EVar "facts"))) (EVar "order")) (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EVar "lf") "lfLine"))))) (EVar "omFromFirst"))) (fa "pgOverrides" (EApp (EApp (EApp (EVar "overrides") (EVar "facts")) (EVar "choice")) (EVar "others"))))))))
(DTypeSig false "entryRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "entryRoots" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons PWild (PAs "rest" (PCons PWild PWild))) () (EApp (EVar "reverseL") (EVar "rest"))) (arm PWild () (EVar "roots"))))
(DTypeSig false "namesOf" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "namesOf" ((PVar "lines")) (EApp (EVar "omFromFirst") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")))) (EVar "lines"))))
(DTypeSig false "packageNames" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "packageNames" ((PVar "facts") (PVar "choice") (PVar "cs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EVar "namesOf") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "cs")))
(DTypeSig false "overrides" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))))
(DFunDef false "overrides" ((PVar "facts") (PVar "choice") (PVar "others")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "overrideOf") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "others")))
(DTypeSig false "overrideOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine"))))))))
(DFunDef false "overrideOf" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")) (arm (PCon "Some" (PVar "chosen")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "chosen") "lfCanon") (EFieldAccess (EVar "lf") "lfCanon")) (EApp (EVar "not") (EFieldAccess (EVar "lf") "lfExists")))) (EListLit (ETuple (EFieldAccess (EVar "lf") "lfLine") (EFieldAccess (EVar "chosen") "lfLine"))) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "rootName" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "rootName" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (EFieldAccess (EVar "g") "pgRootNames")))
(DTypeSig true "rootOverrides" (TyFun (TyCon "PackageGraph") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))
(DFunDef false "rootOverrides" ((PVar "g")) (EFieldAccess (EVar "g") "pgOverrides"))
(DTypeSig false "canonOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonOf" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EApp (EVar "omLookup") (EVar "root")) (EFieldAccess (EVar "g") "pgCanon"))))
(DData Abstract "PackageCtx" () ((variant "PackageCtx" (ConNamed (field "pcRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pcNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pcDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine")))))) ())
(DTypeSig true "contextOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "PackageCtx"))))
(DFunDef false "contextOf" ((PVar "g") (PVar "root")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (DoLet false false (PVar "entryCtx") (ERecordCreate "PackageCtx" ((fa "pcRoots" (EFieldAccess (EVar "g") "pgRoots")) (fa "pcNames" (EFieldAccess (EVar "g") "pgEntryNames")) (fa "pcDeclarers" (EFieldAccess (EVar "g") "pgDeclarers"))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgEntryCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EFieldAccess (EVar "g") "pgRoots"))))) (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "c")) (EFieldAccess (EVar "g") "pgStdlibCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EVar "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "omEmpty")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "g") "pgPackages")) (arm (PCon "Some" (PVar "names")) () (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EVar "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "names"))))) (arm (PCon "None") () (EVar "entryCtx"))))))))
(DTypeSig false "ownRootFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownRootFirst" ((PVar "root") (PList)) (EListLit (EVar "root")))
(DFunDef false "ownRootFirst" ((PVar "root") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EVar "r") (EVar "root")) (EBinOp "::" (EVar "r") (EVar "rs")) (EBinOp "::" (EVar "root") (EBinOp "::" (EVar "r") (EVar "rs")))))
(DTypeSig true "declaredContext" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "PackageCtx"))))
(DFunDef false "declaredContext" ((PVar "deps") (PVar "roots")) (ERecordCreate "PackageCtx" ((fa "pcRoots" (EVar "roots")) (fa "pcNames" (EApp (EVar "omFromFirst") (EVar "deps"))) (fa "pcDeclarers" (EVar "omEmpty")))))
(DData Public "ImportTarget" () ((variant "Found" (ConPos (TyCon "String") (TyCon "String"))) (variant "NotInPackage" (ConPos (TyCon "String") (TyCon "String"))) (variant "Undeclared" (ConPos (TyCon "DepLine"))) (variant "NotFound" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ImportTarget")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Found" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NotInPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Undeclared" (PVar "$der$a0")) (PCon "Undeclared" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImportTarget")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Found ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotInPackage ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Undeclared" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Undeclared ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NotFound") () (ELit (LString "NotFound")))))))
(DTypeSig true "resolveImport" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))
(DFunDef false "resolveImport" ((PVar "ctx") (PVar "modId")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId")) (arm (PList) () (EVar "NotFound")) (arm (PCons (PVar "seg0") (PVar "rest")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcNames")) (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EApp (EVar "inPackage") (EVar "seg0")) (EVar "root")) (EVar "rest"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "firstUnder") (EFieldAccess (EVar "ctx") "pcRoots")) (EVar "modId")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcDeclarers")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Undeclared") (EVar "l"))) (arm (PCon "None") () (EVar "NotFound"))))))))))
(DTypeSig false "inPackage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ImportTarget"))))))
(DFunDef false "inPackage" ((PVar "name") (PVar "root") (PList)) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root")))
(DFunDef false "inPackage" ((PVar "name") (PVar "root") (PVar "segs")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "root")) (EVar "segs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root")) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root"))))))
(DTypeSig false "firstUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ImportTarget"))))))
(DFunDef false "firstUnder" ((PList) PWild) (EVar "None"))
(DFunDef false "firstUnder" ((PCons (PVar "r") (PVar "rs")) (PVar "modId")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "r")) (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (EApp (EApp (EVar "Found") (EVar "path")) (EVar "r"))) (EApp (EApp (EVar "firstUnder") (EVar "rs")) (EVar "modId"))))))
(DTypeSig false "modulePath" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "modulePath" ((PVar "root") (PVar "segs")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "segs")) (ELit (LString ".mdk")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "splitNl" false) (mem "startsWith" false) (mem "sortUniqS" false))))
(DData Public "DepLine" () ((variant "DepLine" (ConNamed (field "dlManifest" (TyCon "String")) (field "dlLine" (TyCon "Int")) (field "dlName" (TyCon "String")) (field "dlPath" (TyCon "String")) (field "dlRoot" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "DepLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlRoot" (PVar "$der$a4"))) false) (PRec "DepLine" ((rf "dlManifest" (PVar "$der$b0")) (rf "dlLine" (PVar "$der$b1")) (rf "dlName" (PVar "$der$b2")) (rf "dlPath" (PVar "$der$b3")) (rf "dlRoot" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "DepLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlRoot" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DepLine {")) (ELit (LString " dlManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dlLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dlName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", dlPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", dlRoot = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig true "findManifestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findManifestDir" ((PVar "cur")) (EIf (EApp (EVar "fileExists") (EApp (EVar "stringConcat") (EListLit (EVar "cur") (ELit (LString "/medaka.toml"))))) (EApp (EVar "Some") (EVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "dirOf") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (EVar "cur")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "findManifestDir") (EVar "p")))))))
(DTypeSig false "manifestPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "manifestPath" ((PVar "dir")) (EApp (EVar "stringConcat") (EListLit (EVar "dir") (ELit (LString "/medaka.toml")))))
(DTypeSig false "withManifest" (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "withManifest" ((PVar "dir") (PVar "none") (PVar "f")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "manifestPath") (EVar "dir"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "none")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "f") (EVar "src")))) (EVar "none")))))
(DTypeSig true "readDepLines" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "readDepLines" ((PVar "dir")) (EApp (EApp (EApp (EVar "withManifest") (EVar "dir")) (EListLit)) (EApp (EVar "depLinesOf") (EVar "dir"))))
(DTypeSig false "depLinesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "depLinesOf" ((PVar "dir") (PVar "src")) (EApp (EApp (EApp (EVar "scanDeps") (EVar "dir")) (EApp (EVar "manifestPath") (EVar "dir"))) (EApp (EVar "splitNl") (EVar "src"))))
(DTypeSig true "readPackageName" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readPackageName" ((PVar "dir")) (EApp (EApp (EApp (EVar "withManifest") (EVar "dir")) (EVar "None")) (ELam ((PVar "src")) (EApp (EVar "packageNameOf") (EApp (EVar "splitNl") (EVar "src"))))))
(DTypeSig false "packageNameOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "packageNameOf" ((PVar "srcLines")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "inPackage") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "code") (EApp (EVar "codeOf") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "code")) (EApp (EApp (EVar "go") (EBinOp "==" (EVar "code") (ELit (LString "[package]")))) (EVar "rest")) (EIf (EBinOp "&&" (EVar "inPackage") (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "code")) (ELit (LString "name")))) (EApp (EVar "Some") (EApp (EVar "depValue") (EApp (EVar "Str.trimAscii") (EVar "line")))) (EApp (EApp (EVar "go") (EVar "inPackage")) (EVar "rest"))))))))) (EApp (EApp (EVar "go") (EVar "False")) (EVar "srcLines"))))
(DTypeSig false "scanDeps" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DepLine"))))))
(DFunDef false "scanDeps" ((PVar "dir") (PVar "manifest") (PVar "srcLines")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "inDeps") (PVar "n") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "code") (EApp (EVar "codeOf") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "code")) (EApp (EApp (EApp (EVar "go") (EBinOp "==" (EVar "code") (ELit (LString "[dependencies]")))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EIf (EBinOp "||" (EApp (EVar "not") (EVar "inDeps")) (EBinOp "==" (EVar "code") (ELit (LString "")))) (EApp (EApp (EApp (EVar "go") (EVar "inDeps")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "keyBeforeEq") (EVar "code"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EApp (EVar "go") (EVar "inDeps")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "depValue") (EVar "t"))) (DoExpr (EBinOp "::" (ERecordCreate "DepLine" ((fa "dlManifest" (EVar "manifest")) (fa "dlLine" (EVar "n")) (fa "dlName" (EVar "k")) (fa "dlPath" (EVar "written")) (fa "dlRoot" (EApp (EApp (EVar "joinPathL") (EVar "dir")) (EVar "written"))))) (EApp (EApp (EApp (EVar "go") (EVar "inDeps")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "False")) (ELit (LInt 1))) (EVar "srcLines"))))
(DTypeSig false "codeOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "codeOf" ((PVar "line")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "line") (EVar "Str.trimAscii")) (EVar "beforeComment")) (EVar "Str.trimAscii")))
(DTypeSig false "beforeComment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "beforeComment" ((PVar "t")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "#"))) (EVar "t")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "t"))) (arm (PCon "None") () (EVar "t"))))
(DTypeSig false "depValue" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "depValue" ((PVar "t")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawValAfterEq") (EVar "t"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "raw"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "raw")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EVar "n")) (EVar "raw"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "raw"))) (arm (PCon "None") () (EApp (EVar "unquote") (EVar "raw")))) (EApp (EVar "Str.trimAscii") (EApp (EVar "beforeComment") (EVar "raw")))))))
(DTypeSig true "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "keyBeforeEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyBeforeEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "valAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valAfterEq" ((PVar "line")) (EApp (EVar "unquote") (EApp (EVar "rawValAfterEq") (EVar "line"))))
(DTypeSig true "rawValAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rawValAfterEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "joinPathL" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPathL" ((PVar "root") (PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EVar "p") (EIf (EBinOp "==" (EVar "root") (ELit (LString ""))) (EVar "p") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EVar "p"))))))
(DData Public "ShadowOwner" () ((variant "DeclaringPackage" (ConPos)) (variant "RootPackage" (ConPos)) (variant "StdlibPackage" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowOwner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclaringPackage") (PCon "DeclaringPackage")) () (EVar "True")) (arm (PTuple (PCon "RootPackage") (PCon "RootPackage")) () (EVar "True")) (arm (PTuple (PCon "StdlibPackage") (PCon "StdlibPackage")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowOwner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeclaringPackage") () (ELit (LString "DeclaringPackage"))) (arm (PCon "RootPackage") () (ELit (LString "RootPackage"))) (arm (PCon "StdlibPackage") () (ELit (LString "StdlibPackage")))))))
(DData Public "ShadowKind" () ((variant "ShadowModule" (ConPos)) (variant "ShadowDirectory" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ShadowModule") (PCon "ShadowModule")) () (EVar "True")) (arm (PTuple (PCon "ShadowDirectory") (PCon "ShadowDirectory")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ShadowModule") () (ELit (LString "ShadowModule"))) (arm (PCon "ShadowDirectory") () (ELit (LString "ShadowDirectory")))))))
(DData Public "Shadowed" () ((variant "Shadowed" (ConNamed (field "shOwner" (TyCon "ShadowOwner")) (field "shKind" (TyCon "ShadowKind")) (field "shPath" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Shadowed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) (PRec "Shadowed" ((rf "shOwner" (PVar "$der$b0")) (rf "shKind" (PVar "$der$b1")) (rf "shPath" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Shadowed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Shadowed {")) (ELit (LString " shOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", shKind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", shPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "PackageError" () ((variant "TwoRoots" (ConPos (TyCon "DepLine") (TyCon "DepLine"))) (variant "ShadowingName" (ConPos (TyCon "DepLine") (TyCon "Shadowed"))) (variant "MissingDirectory" (ConPos (TyCon "DepLine")))) ())
(DImpl true "Eq" ((TyCon "PackageError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TwoRoots" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ShadowingName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MissingDirectory" (PVar "$der$a0")) (PCon "MissingDirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwoRoots ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShadowingName ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MissingDirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingDirectory ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LineFact" () ((variant "LineFact" (ConNamed (field "lfLine" (TyCon "DepLine")) (field "lfCanon" (TyCon "String")) (field "lfExists" (TyCon "Bool")) (field "lfShadows" (TyApp (TyCon "Option") (TyCon "Shadowed")))))) ())
(DImpl true "Eq" ((TyCon "LineFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfExists" (PVar "$der$a2")) (rf "lfShadows" (PVar "$der$a3"))) false) (PRec "LineFact" ((rf "lfLine" (PVar "$der$b0")) (rf "lfCanon" (PVar "$der$b1")) (rf "lfExists" (PVar "$der$b2")) (rf "lfShadows" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "LineFact")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfExists" (PVar "$der$a2")) (rf "lfShadows" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LineFact {")) (ELit (LString " lfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lfCanon = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", lfExists = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", lfShadows = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Private "Facts" () ((variant "Facts" (ConNamed (field "fRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "fStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "fCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fRootCanon" (TyCon "String")) (field "fPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact"))))))) ())
(DTypeSig false "readFacts" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Facts")))))
(DFunDef false "readFacts" ((PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "lastRoot") (EVar "roots"))) (DoLet false false (PVar "entryDir") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOr") (EVar "entryDir")) (EApp (EVar "findManifestDir") (EVar "entryDir")))) (DoLet false false (PVar "rootCanon") (EApp (EVar "canonicalizePath") (EVar "rootDir"))) (DoExpr (ERecordCreate "Facts" ((fa "fRoots" (EVar "roots")) (fa "fStdlib" (EVar "stdlib")) (fa "fCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EVar "canonicalizePath") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (fa "fRootCanon" (EVar "rootCanon")) (fa "fPackages" (EApp (EApp (EApp (EApp (EVar "readPackages") (EVar "rootDir")) (EVar "stdlib")) (EListLit (ETuple (EVar "rootCanon") (EVar "rootDir")))) (EVar "omEmpty"))))))))
(DTypeSig false "lastRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastRoot" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EVar "r"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "readPackages" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact"))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact")))))))))
(DFunDef false "readPackages" ((PVar "rootDir") (PVar "stdlib") (PVar "pending0") (PVar "seen0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EVar "seen")) (clause ((PCons (PTuple (PVar "c") (PVar "dir")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "lineFact") (EVar "dir")) (EVar "rootDir")) (EVar "stdlib"))) (EApp (EVar "readDepLines") (EVar "dir")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "lineTargets") (EVar "lines")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "lines")) (EVar "seen"))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "seen0"))))
(DTypeSig false "lineFact" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "LineFact")))))))
(DFunDef false "lineFact" ((PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "l")) (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EApp (EVar "canonicalizePath") (EFieldAccess (EVar "l") "dlRoot"))) (fa "lfExists" (EApp (EVar "fileExists") (EFieldAccess (EVar "l") "dlRoot"))) (fa "lfShadows" (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EFieldAccess (EVar "l") "dlName"))))))
(DTypeSig false "lineTargets" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "lineTargets" ((PList)) (EListLit))
(DFunDef false "lineTargets" ((PCons (PVar "lf") (PVar "rest"))) (EIf (EFieldAccess (EVar "lf") "lfExists") (EBinOp "::" (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")) (EApp (EVar "lineTargets") (EVar "rest"))) (EApp (EVar "lineTargets") (EVar "rest"))))
(DTypeSig false "shadowedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed"))))))))
(DFunDef false "shadowedBy" ((PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "name")) (EApp (EApp (EVar "firstEntry") (EVar "name")) (EBinOp "++" (EListLit (ETuple (EVar "DeclaringPackage") (EVar "dir")) (ETuple (EVar "RootPackage") (EVar "rootDir"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "StdlibPackage") (EVar "s")))) (EApp (EMethodRef "toList") (EVar "stdlib"))))))
(DTypeSig false "firstEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ShadowOwner") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed"))))))
(DFunDef false "firstEntry" (PWild (PList)) (EVar "None"))
(DFunDef false "firstEntry" ((PVar "name") (PCons (PTuple (PVar "owner") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "found") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EApp (EVar "topLevelEntry") (EVar "owner")) (EVar "dir")) (EVar "name")))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EVar "p"))) (arm (PCon "None") () (EApp (EApp (EVar "firstEntry") (EVar "name")) (EVar "rest")))))))
(DTypeSig false "topLevelEntry" (TyFun (TyCon "ShadowOwner") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed")))))))
(DFunDef false "topLevelEntry" ((PVar "owner") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdk")))) (DoLet false false (PVar "sub") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowModule")) (fa "shPath" (EVar "file"))))) (EMatch (EApp (EVar "listDir") (EMethodRef "sub")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowDirectory")) (fa "shPath" (EMethodRef "sub")))))) (arm (PCon "Err" PWild) () (EVar "None")))))))
(DData Abstract "PackageGraph" () ((variant "PackageGraph" (ConNamed (field "pgRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pgStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgStdlibCanon" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgEntryCanon" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pgEntryNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "pgCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgRootNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine"))) (field "pgOverrides" (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine"))))))) ())
(DTypeSig true "packageGraphOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))))
(DFunDef false "packageGraphOf" ((PVar "entry") (PVar "roots")) (EApp (EVar "decide") (EApp (EApp (EVar "readFacts") (EVar "entry")) (EVar "roots"))))
(DTypeSig false "decide" (TyFun (TyCon "Facts") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))
(DFunDef false "decide" ((PVar "facts")) (EBlock (DoLet false false (PVar "choice") (EApp (EVar "rootChoice") (EVar "facts"))) (DoLet false false (PVar "order") (EApp (EApp (EVar "reachOrder") (EVar "facts")) (EVar "choice"))) (DoLet false false (PVar "lineErrs") (EApp (EApp (EApp (EVar "lineErrors") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoLet false false (PVar "twoRoots") (EApp (EApp (EApp (EVar "twoRootErrors") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoExpr (EMatch (EBinOp "++" (EVar "lineErrs") (EVar "twoRoots")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "graphOf") (EVar "facts")) (EVar "choice")) (EVar "order")))) (arm (PVar "errs") () (EApp (EVar "Err") (EVar "errs")))))))
(DTypeSig false "rootChoice" (TyFun (TyCon "Facts") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))
(DFunDef false "rootChoice" ((PVar "facts")) (EApp (EVar "omFromFirst") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EVar "lf")))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))))
(DTypeSig false "omFromFirst" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "omFromFirst" ((PVar "pairs")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "omEmpty")))
(DTypeSig false "linesOf" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact")))))
(DFunDef false "linesOf" ((PVar "facts") (PVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fPackages"))))
(DTypeSig false "effectiveLine" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "LineFact"))))))
(DFunDef false "effectiveLine" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EIf (EBinOp "==" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EVar "lf") (EApp (EApp (EVar "optionOr") (EVar "lf")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")))))
(DTypeSig false "reachOrder" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachOrder" ((PVar "facts") (PVar "choice")) (ELetGroup ((lgb "root" (clause () (EFieldAccess (EVar "facts") "fRootCanon"))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PVar "frontier")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "newTargets") (EVar "seen")) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "childrenOf") (EVar "facts")) (EVar "choice"))) (EVar "frontier"))))) (DoExpr (EBinOp "++" (EVar "frontier") (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EVar "next")) (EVar "seen"))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "root"))) (EVar "omEmpty"))) (EListLit (EVar "root")))))
(DTypeSig false "childrenOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "childrenOf" ((PVar "facts") (PVar "choice") (PVar "c")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c")) (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c")))) (EApp (EMethodRef "filter") (ELam ((PVar "lf")) (EFieldAccess (EVar "lf") "lfExists")))) (EApp (EMethodRef "map") (ELam ((PVar "lf")) (EFieldAccess (EVar "lf") "lfCanon")))))
(DTypeSig false "newTargets" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newTargets" ((PVar "seen") (PVar "cs")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen"))))) (EVar "cs")))
(DTypeSig false "replaced" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "Bool"))))))
(DFunDef false "replaced" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice"))))
(DTypeSig false "lineErrors" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PackageError"))))))
(DFunDef false "lineErrors" ((PVar "facts") (PVar "choice") (PVar "order")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "lineFaults") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "order")))
(DTypeSig false "lineFaults" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "lineFaults" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EBlock (DoLet false false (PVar "shadow") (EMatch (EFieldAccess (EVar "lf") "lfShadows") (arm (PCon "Some" (PVar "what")) () (EListLit (EApp (EApp (EVar "ShadowingName") (EFieldAccess (EVar "lf") "lfLine")) (EVar "what")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "missing") (EIf (EBinOp "||" (EFieldAccess (EVar "lf") "lfExists") (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf"))) (EListLit) (EListLit (EApp (EVar "MissingDirectory") (EFieldAccess (EVar "lf") "lfLine"))))) (DoExpr (EBinOp "++" (EVar "shadow") (EVar "missing")))))
(DTypeSig false "twoRootErrors" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PackageError"))))))
(DFunDef false "twoRootErrors" ((PVar "facts") (PVar "choice") (PVar "order")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "requirements") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EVar "namedTwoRoots") (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))) (EApp (EVar "omKeys") (EVar "byName"))))))
(DTypeSig false "namedTwoRoots" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "List") (TyCon "PackageError"))))
(DFunDef false "namedTwoRoots" ((PCon "None")) (EListLit))
(DFunDef false "namedTwoRoots" ((PCon "Some" (PVar "byRoot"))) (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EVar "byRoot")))) (EApp (EVar "omKeys") (EVar "byRoot"))) (arm (PCons (PCon "Some" (PVar "first")) (PVar "rest")) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "twoRootsWith") (EVar "first"))) (EVar "rest"))) (arm PWild () (EListLit))))
(DTypeSig false "twoRootsWith" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "Option") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "PackageError")))))
(DFunDef false "twoRootsWith" ((PVar "first") (PCon "Some" (PVar "other"))) (EListLit (EApp (EApp (EVar "TwoRoots") (EFieldAccess (EVar "first") "lfLine")) (EFieldAccess (EVar "other") "lfLine"))))
(DFunDef false "twoRootsWith" (PWild (PCon "None")) (EListLit))
(DTypeSig false "requirements" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact")))))))
(DFunDef false "requirements" ((PVar "facts") (PVar "choice") (PVar "order")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "lf")) (EApp (EApp (EVar "addRequirement") (EVar "lf")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "standing") (EVar "facts")) (EVar "choice"))) (EVar "order"))))
(DTypeSig false "standing" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact"))))))
(DFunDef false "standing" ((PVar "facts") (PVar "choice") (PVar "c")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "lf")) (EBinOp "&&" (EFieldAccess (EVar "lf") "lfExists") (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf")))))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))
(DTypeSig false "addRequirement" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))))
(DFunDef false "addRequirement" ((PVar "lf") (PVar "acc")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (DoLet false false (PVar "byRoot") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "byRoot")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "lf")) (EVar "byRoot"))) (EVar "acc"))))))
(DTypeSig false "graphOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "PackageGraph")))))
(DFunDef false "graphOf" ((PVar "facts") (PVar "choice") (PVar "order")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "facts") "fRootCanon")))) (EVar "order"))) (DoLet false false (PVar "effective") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "order"))) (DoExpr (ERecordCreate "PackageGraph" ((fa "pgRoots" (EFieldAccess (EVar "facts") "fRoots")) (fa "pgStdlib" (EFieldAccess (EVar "facts") "fStdlib")) (fa "pgStdlibCanon" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "omLookup") (EVar "s")) (EFieldAccess (EVar "facts") "fCanon"))))) (EFieldAccess (EVar "facts") "fStdlib"))) (fa "pgEntryCanon" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "optionOr") (EVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EFieldAccess (EVar "facts") "fCanon"))))) (EApp (EVar "entryRoots") (EFieldAccess (EVar "facts") "fRoots")))) (EVar "omEmpty"))) (fa "pgEntryNames" (EApp (EVar "namesOf") (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))) (fa "pgPackages" (EApp (EApp (EApp (EVar "packageNames") (EVar "facts")) (EVar "choice")) (EVar "others"))) (fa "pgCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot") (EFieldAccess (EVar "lf") "lfCanon")))) (EVar "effective"))) (EFieldAccess (EVar "facts") "fCanon"))) (fa "pgRootNames" (EApp (EVar "omFromFirst") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")))) (EVar "effective")))) (fa "pgDeclarers" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "linesOf") (EVar "facts"))) (EVar "order")) (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EVar "lf") "lfLine"))))) (EVar "omFromFirst"))) (fa "pgOverrides" (EApp (EApp (EApp (EVar "overrides") (EVar "facts")) (EVar "choice")) (EVar "others"))))))))
(DTypeSig false "entryRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "entryRoots" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons PWild (PAs "rest" (PCons PWild PWild))) () (EApp (EVar "reverseL") (EVar "rest"))) (arm PWild () (EVar "roots"))))
(DTypeSig false "namesOf" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "namesOf" ((PVar "lines")) (EApp (EVar "omFromFirst") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")))) (EVar "lines"))))
(DTypeSig false "packageNames" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "packageNames" ((PVar "facts") (PVar "choice") (PVar "cs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EVar "namesOf") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "cs")))
(DTypeSig false "overrides" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))))
(DFunDef false "overrides" ((PVar "facts") (PVar "choice") (PVar "others")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "overrideOf") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "others")))
(DTypeSig false "overrideOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine"))))))))
(DFunDef false "overrideOf" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")) (arm (PCon "Some" (PVar "chosen")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "chosen") "lfCanon") (EFieldAccess (EVar "lf") "lfCanon")) (EApp (EVar "not") (EFieldAccess (EVar "lf") "lfExists")))) (EListLit (ETuple (EFieldAccess (EVar "lf") "lfLine") (EFieldAccess (EVar "chosen") "lfLine"))) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "rootName" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "rootName" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (EFieldAccess (EVar "g") "pgRootNames")))
(DTypeSig true "rootOverrides" (TyFun (TyCon "PackageGraph") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))
(DFunDef false "rootOverrides" ((PVar "g")) (EFieldAccess (EVar "g") "pgOverrides"))
(DTypeSig false "canonOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonOf" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EApp (EVar "omLookup") (EVar "root")) (EFieldAccess (EVar "g") "pgCanon"))))
(DData Abstract "PackageCtx" () ((variant "PackageCtx" (ConNamed (field "pcRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pcNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pcDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine")))))) ())
(DTypeSig true "contextOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "PackageCtx"))))
(DFunDef false "contextOf" ((PVar "g") (PVar "root")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (DoLet false false (PVar "entryCtx") (ERecordCreate "PackageCtx" ((fa "pcRoots" (EFieldAccess (EVar "g") "pgRoots")) (fa "pcNames" (EFieldAccess (EVar "g") "pgEntryNames")) (fa "pcDeclarers" (EFieldAccess (EVar "g") "pgDeclarers"))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgEntryCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EFieldAccess (EVar "g") "pgRoots"))))) (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "c")) (EFieldAccess (EVar "g") "pgStdlibCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "omEmpty")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "g") "pgPackages")) (arm (PCon "Some" (PVar "names")) () (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "names"))))) (arm (PCon "None") () (EVar "entryCtx"))))))))
(DTypeSig false "ownRootFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownRootFirst" ((PVar "root") (PList)) (EListLit (EVar "root")))
(DFunDef false "ownRootFirst" ((PVar "root") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EVar "r") (EVar "root")) (EBinOp "::" (EVar "r") (EVar "rs")) (EBinOp "::" (EVar "root") (EBinOp "::" (EVar "r") (EVar "rs")))))
(DTypeSig true "declaredContext" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "PackageCtx"))))
(DFunDef false "declaredContext" ((PVar "deps") (PVar "roots")) (ERecordCreate "PackageCtx" ((fa "pcRoots" (EVar "roots")) (fa "pcNames" (EApp (EVar "omFromFirst") (EVar "deps"))) (fa "pcDeclarers" (EVar "omEmpty")))))
(DData Public "ImportTarget" () ((variant "Found" (ConPos (TyCon "String") (TyCon "String"))) (variant "NotInPackage" (ConPos (TyCon "String") (TyCon "String"))) (variant "Undeclared" (ConPos (TyCon "DepLine"))) (variant "NotFound" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ImportTarget")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Found" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NotInPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Undeclared" (PVar "$der$a0")) (PCon "Undeclared" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImportTarget")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Found ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotInPackage ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Undeclared" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Undeclared ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NotFound") () (ELit (LString "NotFound")))))))
(DTypeSig true "resolveImport" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))
(DFunDef false "resolveImport" ((PVar "ctx") (PVar "modId")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId")) (arm (PList) () (EVar "NotFound")) (arm (PCons (PVar "seg0") (PVar "rest")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcNames")) (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EApp (EVar "inPackage") (EVar "seg0")) (EVar "root")) (EVar "rest"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "firstUnder") (EFieldAccess (EVar "ctx") "pcRoots")) (EVar "modId")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcDeclarers")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Undeclared") (EVar "l"))) (arm (PCon "None") () (EVar "NotFound"))))))))))
(DTypeSig false "inPackage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ImportTarget"))))))
(DFunDef false "inPackage" ((PVar "name") (PVar "root") (PList)) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root")))
(DFunDef false "inPackage" ((PVar "name") (PVar "root") (PVar "segs")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "root")) (EVar "segs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root")) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root"))))))
(DTypeSig false "firstUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ImportTarget"))))))
(DFunDef false "firstUnder" ((PList) PWild) (EVar "None"))
(DFunDef false "firstUnder" ((PCons (PVar "r") (PVar "rs")) (PVar "modId")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "r")) (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (EApp (EApp (EVar "Found") (EVar "path")) (EVar "r"))) (EApp (EApp (EVar "firstUnder") (EVar "rs")) (EVar "modId"))))))
(DTypeSig false "modulePath" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "modulePath" ((PVar "root") (PVar "segs")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "segs")) (ELit (LString ".mdk")))))
