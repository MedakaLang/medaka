# META
source_lines=3909
stages=DESUGAR,MARK
# SOURCE
-- Unit emission: each module of a program lowered on its own, against what the
-- modules it imports hand on, as GHC compiles a module against the interfaces
-- of its imports.  A unit sees its import closure and nothing else: its
-- declarations are its module's whole and, of each module of the closure, only
-- the declarations that have no body (`bodiless`); a reference to another
-- module's function, value or instance resolves against that module's rows
-- (`ir.core_ir.LinkedRows`).  So what a unit emits is a function of its own
-- module, of what its closure handed on (`UnitOut`) and of the ids the program
-- gives the closure's types and files (`UnitRun.runIdentity`).
--
-- That is what a unit store keys a unit by (`weakKey`, `strongKey`): under
-- `MEDAKA_UNIT_STORE` a unit whose key the store holds is not lowered again.
-- Its IR is the stored file, and what it hands on is read back only when a unit
-- that sees it has to be lowered.  The key holds a digest of what each unit of
-- the closure hands on, not of its source.  What a unit tells of one name (a
-- body it exposes, a function's row, a signature) is in the key of the units
-- whose lowering read that name and of no other, so an edit that changes
-- nothing a unit read leaves that unit stored
-- (docs/design/SEPARATE-COMPILATION-DESIGN.md, 2.5 and 2.6).
--
-- Modules arrive dependency-first, so everything a unit reads exists when the
-- unit is lowered.

import map as BM
import backend.bc_native_exports.{clausesRefs}
import backend.emit_plan.{EmitPlan, buildEmitPlanWithIdentity}
import backend.emit_target.{Backend(..)}
import backend.extern_catalog.{RuntimeExternDomain}
import backend.package_identity.{
  IdentityPlan, PackageIdentity, planNamedIdentity, sitePackable
}
import backend.package_interface.{linkedInstancesOf}
import backend.package_plan.{
  PackageBinding, PackageBindingKind(..), PackagePlan, planPackage
}
import driver.emit_diagnostics.{refuseLlvmSymbolDefects}
import driver.emit_child.{emitWarnedEnv, siblingStandInsEnv, siblingTargetEnv}
import path.{dirname}
import driver.loader.{loadedSourceDigest, loadedSourceOf}
import support.replace_file.{writeAllAtomically}
import frontend.ast.{
  BinderId(..), Decl(..), LetBind(..), Loc(..), Pat(..), RecPatField(..),
  SiblingPair, bareDecl, noBinderId, noDeclLoc, unminted
}
import frontend.marker.{declRefs}
import frontend.observed_decls.{
  ObservedParts, TypedPart, broughtNames, observedDecls, observedParts,
  typeAloneNames, typeName
}
import frontend.desugar.{freshBinderId}
import frontend.visibility.{directIn, nsValues, useModuleIds}
import ir.core_ir.{
  CArm(..), CBind(..), CClause(..), CExpr(..), CField(..), CGuard(..),
  CStmt(..), CImplBody(..), CImplEntry(..), CProgram(..), bindersAsked,
  bodiesRead, bodyReads, entryArityKey, entryKey, entryMethod, entryParts,
  exposeBodies, LinkedBinding(..), LinkedRows(..), LinkedUnfolding(..),
  linkedRowsOf, notingReads, siteRef, siteRefOf, UnfoldTarget(..), unitRows
}
import ir.method_facts.{ctorFieldTypeNames}
import ir.core_ir_lower.{lowerUnit}
import ir.lower_passes.{noInlineFnNames}
import ir.core_opt_num_sites.{numTestClash}
import ir.core_locs.{mapBindLocs, mapEntryLocs, mapUnfoldingLocs}
import ir.core_opt_inline.{inlineBudget}
import ir.core_opt_unfold.{tableHeadNames, unfoldingRows}
import ir.core_pass.{LintWhen(..), PassConfig}
import ir.core_codec.{Reader, Writer, decodeStream, encodeStream, rStr, wStr}
import ir.core_walk.{bindName, foldExpr, nodeCount}
import ir.unit_rows.{
  UnitRows(..),
  bodyBinderIds,
  decodeUnitRows,
  encodeUnitRows,
  renumberUnitRows,
}
import backend.llvm_emit_unit_facts.{
  UnitFacts,
  mergedUnitFacts,
  decodeUnitFacts,
  encodeUnitFacts,
  namedUnitFacts,
  restOfUnitFacts,
  unitFactsAmong,
  unitImplHeads,
}
import backend.llvm_emit_units.{emitUnit}
import backend.llvm_emit_input.{
  makeEmitInput, withNoInlineFns, withProgramProfile, withSelfChecks, withUnit
}
import hash_map.{HashMap, new, get, insertInPlace, keys as hashKeys}
import list.{findMap, range, reverse, sort, sortOn, take, zip}
import string.{contains, endsWith, join, lines, split, splitOnce, startsWith}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omSize,
}
import support.sexp_value.{SExp(..)}
import support.stage_count.{stageExit}
import support.timer.{perfEnabled}
import support.symbol_encoding.{encodePair}
import tools.source_tokens.{Tok, identifierTokens}
import support.util.{joinNl, listLen}
import types.capability_manifest.{ManifestRequirement(..)}
import types.dispatch_keys.{buildCtorToType}
import types.extern_source.{ExternSource}
import types.interface_frame.{sha256Hex}
import types.prelude_elab.{mapTreeIds}
import types.program_facts.{ProgramFacts}
import types.runtime_types.{BinderRow, addBinderRows, binderRowIn}
import types.target_profile.{targetProfileEnv}
import driver.confine_profile.{confineEmitEnv}
import frontend.decl_heads.{hasHeadBody}

-- ── the declarations a unit is lowered from ──────────────────────────────────

-- The declarations the unit of module [mid] is lowered from, when [units] are
-- the modules it sees.
unitDeclarations : String -> List (String, List Decl) -> List Decl
unitDeclarations mid units =
  flatMap
    ((other, decls) => if other == mid then decls else filter bodiless decls)
    units

-- Whether a declaration has no function or method body a unit would lower.
bodiless : Decl -> Bool
bodiless (DAttrib _ inner) = bodiless inner
bodiless (DData { ... }) = True
bodiless (DNewtype { ... }) = True
bodiless (DInterface { ... }) = True
bodiless (DExtern _) = True
bodiless (DTypeAlias { ... }) = True
bodiless (DEffect _ _ _ _ _ _) = True
-- lint-disable-next-line rule-walker-wildcard
bodiless _ = False

-- Each module of [units] with the modules it sees: itself and every module it
-- imports, directly or not, and `core`.  The [entry] module sees them all: its
-- `main` runs every unit's initialiser.
importClosures : String -> List (String, List Decl) -> OrdMap (OrdMap Unit)
importClosures entry units =
  let every = omFromNames (map fst units) omEmpty
  fold
    (acc (mid, decls) =>
      let seen =
        if mid == entry then
          every
        else
          fold
            (set dep => match omLookup dep acc
              Some more => omFromNames (omKeys more) set
              None => set)
            (omFromNames [mid, "core"] omEmpty)
            (useModuleIds decls)
      omInsert mid seen acc)
    omEmpty
    units

-- ── what a unit hands on ─────────────────────────────────────────────────────

-- What a unit hands on to the units that see it: its rows and exposed bodies,
-- and what the emitter learned of it.
data UnitOut = UnitOut { outRows : UnitRows, outFacts : UnitFacts }

-- The rows a unit that sees the units of [outs], in order, is lowered against.
rowsOver : List UnitOut -> LinkedRows
rowsOver outs =
  let rows = map (out => (out : UnitOut).outRows) outs
  exposeBodies
    (linkedRowsOf
      (flatMap (r => (r : UnitRows).urBindings) rows)
      (flatMap (r => (r : UnitRows).urInstances) rows)
      (flatMap (r => (r : UnitRows).urUnfoldings) rows))
    (flatMap (r => (r : UnitRows).urBinds) rows)
    (flatMap (r => (r : UnitRows).urEntries) rows)

planBindings : PackagePlan -> List LinkedBinding
planBindings described =
  map
    ((b : PackageBinding) => LinkedBinding {
      lbName = b.coreName,
      lbOwner = b.owner,
      lbArity = match b.kind
        PackageFunction n => n
        PackageGlobal => 0,
      lbDicts = b.dicts,
    })
    described.bindings

-- The bodies the optimised unit [program] exposes: every function that takes a
-- parameter and that nothing marks `@noinline`, and every impl entry, of at
-- most `UnitRun.runBodyLimit` nodes.  `MEDAKA_UNIT_BODIES=0` exposes none.
exposed : UnitRun -> List Decl -> CProgram -> <IO> (List CBind, List CImplEntry)
exposed run declarations (CProgram binds _ _ impls _ _) =
  if getEnv "MEDAKA_UNIT_BODIES" == Some "0" then
    ([], [])
  else
    let kept =
      omFromNames
        (noInlineFnNames declarations ++ run.runConfig.noInline)
        omEmpty
    let within =
      nodes => match run.runBodyLimit
        None => True
        Some limit => nodes <= limit
    (
      filter
        (b => match b
          CBind name (clauses@((CClause (_ :: _) _) :: _)) _ _ =>
            not (omHasKey name kept)
              && within
                (fold (n (CClause _ body) => n + nodeCount body) 0 clauses)
          _ => False)
        binds,
      filter
        (entry => match entry
          CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ body) =>
            within (nodeCount body)
          CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ body) =>
            within (nodeCount body))
        impls,
    )

-- What a unit hands on with its locations made independent of its lines.
data Sited = Sited {
  sitedBinds : List CBind,
  sitedEntries : List CImplEntry,
  sitedUnfoldings : List LinkedUnfolding,
  -- each site table the unit defines, with the sites it holds in order
  sitedTables : List (String, List Loc),
}

-- [binds], [entries] and [unfoldings] as the unit of module [mid] hands them
-- on.  Each location a trap can report becomes a reference into a site table
-- of the unit (`ir.core_ir.siteRef`), one table for each function, and the
-- unit's IR defines the tables.  The text handed on then holds no line of the
-- module, so an edit that only moves lines changes the unit's own IR and no
-- key of a unit that sees it.  `MEDAKA_UNIT_SITES=0` leaves the locations.
sited : String ->
  List CBind ->
  List CImplEntry ->
  List LinkedUnfolding ->
  <IO> Sited
sited mid binds entries unfoldings =
  if getEnv "MEDAKA_UNIT_SITES" == Some "0" then
    Sited {
      sitedBinds = binds,
      sitedEntries = entries,
      sitedUnfoldings = unfoldings,
      sitedTables = [],
    }
  else
    let known = new ()
    let tables = Ref omEmpty
    let at = table => siteIn known tables "\{mid}\n\{table}"
    let sitedBinds =
      map ((b@(CBind name _ _ _)) => mapBindLocs (at name) b) binds
    let sitedEntries =
      map
        (entry =>
          mapEntryLocs (at "\{entryMethod entry}\n\{entryKey entry}") entry)
        entries
    let sitedUnfoldings =
      map
        (row => match row.luTarget
          TopLevel name => mapUnfoldingLocs (at name) row
          ImplEntry method word =>
            mapUnfoldingLocs (at "\{method}\n\{word}") row)
        unfoldings
    let held = !tables
    Sited {
      sitedBinds = sitedBinds,
      sitedEntries = sitedEntries,
      sitedUnfoldings = sitedUnfoldings,
      sitedTables =
        map
          (table => (table, reverse (optionOr [] (omLookup table held))))
          (omKeys held),
    }

-- The reference that stands for [loc] in the site table [table], which takes a
-- new entry when no location of the same file, line and column holds one: a
-- packed site holds no more than those.  A reference (of a body another unit
-- handed on) stays, and a location no trap can report, such as a pattern
-- binder's, which names no file, becomes `noDeclLoc`.
siteIn : HashMap String Int -> Ref (OrdMap (List Loc)) -> String -> Loc -> Loc
siteIn known tables table (loc@(Loc file line col _ _)) =
  if isSome (siteRefOf loc) then
    loc
  else if not (sitePackable loc) then
    noDeclLoc
  else
    let key = "\{table}\n\{file}\n\{intToString line} \{intToString col}"
    match get key known
      Some index => siteRef table index
      None =>
        let sites = optionOr [] (omLookup table !tables)
        let index = listLen sites
        insertInPlace key index known
        tables := omInsert table (loc :: sites) !tables
        siteRef table index

-- [rows] as a later process reads them back: every binder takes an id this
-- process has not given out, since the ordinals a stored body carries are
-- those of the process that wrote it.
freshened : UnitRows -> UnitRows
freshened rows =
  let ids =
    map (r => (r : BinderRow).brId) rows.urBinders
      ++ bodyBinderIds rows.urBinds rows.urEntries
  let table =
    fold
      (acc (BinderId m n) =>
        if n < 0 || isSome (BM.get n acc) then
          acc
        else
          BM.insert n (freshBinderId m) acc)
      BM.empty
      ids
  renumberUnitRows
    (bid => match bid
      BinderId _ n => optionOr bid (BM.get n table))
    rows

-- [rows] as the store holds them: binder n of the unit, counted as the rows
-- and bodies meet them, has the ordinal n.  The ordinals a lowered unit carries
-- are those of the process that lowered it, and a stored unit's text has to be
-- the same whichever process wrote it (`restDigest`).
canonical : UnitRows -> UnitRows
canonical rows =
  let ids =
    map (r => (r : BinderRow).brId) rows.urBinders
      ++ bodyBinderIds rows.urBinds rows.urEntries
  let (table, _) =
    fold
      ((acc, next) (BinderId _ n) =>
        if n < 0 || isSome (BM.get n acc) then
          (acc, next)
        else
          (BM.insert n next acc, next + 1))
      (BM.empty, 0)
      ids
  renumberUnitRows
    (bid => match bid
      BinderId m n => match BM.get n table
        Some ordinal => BinderId m ordinal
        None => bid)
    rows

-- The most nodes an exposed body has: the inliner's budget
-- (`ir.core_opt_inline.inlineBudget`).  A body a unit does not expose can change
-- without the units that see it being lowered again, and the compiler built
-- from units ran no slower with this limit than with none: 62.78 G instructions
-- for a `check` of the CLI both ways (2026-12-23).
-- `MEDAKA_UNIT_BODY_LIMIT` names another, and no limit when it is not a number.
exposedBodyLimit : Int
exposedBodyLimit = inlineBudget

bodyLimitOfEnv : Unit -> <IO> Option Int
bodyLimitOfEnv () = match getEnv "MEDAKA_UNIT_BODY_LIMIT"
  Some text => stringToInt text
  None => Some exposedBodyLimit

-- ── the unit store ───────────────────────────────────────────────────────────

-- A unit store: its directory, the identity of the compiler writing to it with the
-- externs it is given (`externsDigest`), and the digest of the source each module was loaded from, `core` standing for
-- the two prelude texts.
public export data UnitStore = UnitStore {
  storeDir : String,
  storeCompiler : String,
  storeSources : OrdMap String,
  -- the path the loader read each module from
  storePaths : OrdMap String,
}

export
unitStoreEnv : String
unitStoreEnv = "MEDAKA_UNIT_STORE"

-- The store the environment names for the modules [mods] the loader handed
-- over and the prelude texts [prelude]: none when the variable is unset or not
-- an absolute directory, and none for a binary with no build fingerprint, whose
-- units could not be told from another unstamped compiler's.
-- `MEDAKA_UNIT_COMPILER` is the fingerprint when it is set: the build script
-- knows which sources an emitter that carries none was built from.
-- A scratch program of `medaka test` has modules written for one run, each
-- under a name no other run gives: those in the directory of its entry.  They
-- have no source digest here, so no unit of theirs is keyed or kept, and the
-- program leaves no record.
export
unitStoreOfEnv : Option (String, String) ->
  List (String, String, List Decl) ->
  <IO> Option UnitStore
unitStoreOfEnv prelude mods =
  let compiler = match getEnv "MEDAKA_UNIT_COMPILER"
    Some named if named /= "" => named
    _ => buildFingerprint ()
  match (getEnv unitStoreEnv, prelude)
    (Some dir, Some texts) if startsWith "/" dir && compiler /= "" =>
      let (runtimeText, coreText) = texts
      let scratch =
        if isSome (getEnv siblingTargetEnv)
          || optionOr "" (getEnv siblingStandInsEnv)
            /= "" then match reverse mods
          (_, entry, _) :: _ => Some (dirname entry ++ "/")
          [] => None
        else
          None
      let isKept =
        path => match scratch
          Some under => not (startsWith under path)
          None => True
      Some UnitStore {
        storeDir = dir,
        storeCompiler = "\{compiler} \{externsDigest runtimeText}",
        storeSources =
          fold
            (acc (mid, path, _) => match loadedSourceOf path
              Some text if isKept path =>
                omInsert mid (loadedSourceDigest path text) acc
              _ => acc)
            (omInsert
              "core"
              (sha256Hex (sha256Hex runtimeText ++ sha256Hex coreText))
              omEmpty)
            mods,
        storePaths =
          fold (acc (mid, path, _) => omInsert mid path acc) omEmpty mods,
      }
    _ => None

-- The digest of the extern declarations of [runtimeText].  Any unit may call an extern,
-- by its declared type, and no unit's interface names them.  A line that is only a
-- comment is left out, so an edit to the catalog's text keeps every unit.
externsDigest : String -> String
externsDigest runtimeText =
  sha256Hex
    (joinNl (filter (l => not (startsWith "--" l)) (fileLines runtimeText)))

-- A unit's key is made in two steps.  Its weak key holds everything its IR and
-- what it hands on are a function of, except what other units tell by name
-- (`namedItems`, `headItems`, `toldDecls`, `bodyDigests`).  Its key adds the
-- digest of each thing its lowering read by name (`readsOf`), found or not.
-- A lowering reads the same names while each answer is the one it got before,
-- so a unit stored under a key made of the answers a lowering got is the unit
-- a lowering that gets those answers makes.
-- Which names a unit reads is known once it has been lowered: the store keeps
-- the reads of each stored unit beside it, and under a unit's weak key the
-- keys it was last stored under.

-- The weak key of the unit [mid], when the store may hold it.  It holds the
-- compiler, the run's configuration, the module's source, the ids
-- the program gives its types and its file, and the interface digest
-- (`restDigest`) of every other unit it sees, in the order it sees them.  The
-- entry has none: it sees every unit and holds the program's requirement.  A
-- module with no source digest, or one that sees a unit with no interface
-- digest, has none.
weakKey : UnitRun -> UnitState -> String -> List Decl -> Option String
weakKey run state mid decls = match run.runStore
  Some store if mid /= run.runEntry =>
    let others = filter (/= mid) (map fst (visibleTo run mid))
    let seen =
      filterMap
        (other =>
          map (digest => "\{other}=\{digest}") (omLookup other state.stIfaces))
        others
    match omLookup mid store.storeSources
      Some source if length seen == length others =>
        Some
          (sha256Hex
            (joinNl
              ([
                  "mdk-unit-12",
                  store.storeCompiler,
                  run.runKeyConfig.kcUnit,
                  mid,
                  source,
                ]
                ++ identityRows run.runIdentity run.runFiles mid decls
                ++ seen)))
      _ => None
  _ => None

-- The key of a unit whose weak key is [weak] and whose lowering asked for
-- [reads]: each read with its [answer].
strongKey : String -> List String -> (String -> String) -> String
strongKey weak reads answer =
  sha256Hex (joinNl (weak :: map (name => "\{name}=\{answer name}") reads))

-- The answer the unit [mid] gets to the read [name]: the digest of what the
-- units it sees tell under that name, and `-` when none of them tells
-- anything.  A unit reads names of its own, which no unit answers, and the run
-- knows what units it does not see tell.  Several units may answer a shared
-- read (`isShared`), and the answer names each with its digest.
answerTo : UnitRun -> UnitState -> String -> String -> String
answerTo run state mid =
  let seen = optionOr omEmpty (omLookup mid run.runClosures)
  name =>
    if isShared name then match omLookup name state.stShared
      Some owners =>
        let found =
          filter
            ((owner, _) => owner /= mid && omHasKey owner seen)
            (BM.entries owners)
        if isEmpty found then
          "-"
        else
          join "," (map ((owner, digest) => "\{owner}=\{digest}") found)
      None => "-"
    else match omLookup name state.stBodies
      Some (owner, digest) if owner /= mid && omHasKey owner seen => digest
      _ => "-"

-- The names a unit reads, each kind under its own letter: a function's body
-- and an instance's entries of one method (`bodyDigests`); the rows and the
-- emitter facts of a function or value, by its Core name, and the prototype
-- of a symbol (`namedItems`); the signature of a function, by the name its
-- module declares it under, and the constructors of a type, by the name of
-- each constructor and each field, as a source writes them (`typeRead`) and
-- as a program holds them (`heldRead`) (`toldDecls`); and the unfoldings that
-- forward to a head (`headItems`).  A line of a file holds one, so a name that
-- is no line goes by its digest.
functionRead : String -> String
functionRead name = "b:" ++ plainName name

entryRead : String -> String
entryRead key = "e:" ++ plainName key

-- A Core name some module owns is read from its owner; any other name is a
-- copy a pass made, which several units may hold under one name.
rowRead : String -> String
rowRead name = (if isCopyName name then "c:" else "r:") ++ plainName name

symbolRead : String -> String
symbolRead symbol = "s:" ++ plainName symbol

signatureRead : String -> String
signatureRead name = "t:" ++ plainName name

typeRead : String -> String
typeRead name = "d:" ++ plainName name

heldRead : String -> String
heldRead name = "k:" ++ plainName name

headRead : String -> String
headRead head = "h:" ++ plainName head

-- What the unit of module [mid] keeps to itself (`Kept`), all of it.
keptRead : String -> String
keptRead mid = "w:" ++ plainName mid

-- Whether several of the units a unit sees may answer [read].  Two modules
-- may declare one name, a constructor or a field under one name, forward to
-- one head, each define a copy of one worker under one symbol, and each hold
-- a copy a pass made under one name; a Core name is one module's.
isShared : String -> Bool
isShared read =
  startsWith "s:" read
    || startsWith "t:" read
    || startsWith "d:" read
    || startsWith "k:" read
    || startsWith "h:" read
    || startsWith "c:" read

plainName : String -> String
plainName text = if plainField text then text else "#" ++ sha256Hex text

-- The keys the unit with the weak key [weak] was last stored under, latest
-- first: under one weak key a unit has a key for each set of answers its reads
-- got, and a store several trees write to goes back and forth among them.
candidatesPath : UnitStore -> String -> String
candidatesPath store weak = "\{store.storeDir}/\{weak}.keys"

candidateLimit : Int
candidateLimit = 8

-- Every text the store holds but a unit's IR and a list of candidate keys is
-- kept under its own digest, a line before it, and one that does not answer to
-- it is read as absent, as is one cut short: what a unit's files say decides
-- the code of its readers, and the damage would show in none of them.  A
-- candidate key is held to what it is the digest of (`isHeld`), and a unit's IR
-- to the digest beside it, before it is compiled (`driver.unit_objects`).
sealed : String -> String
sealed text = "\{sha256Hex text}\n\{text}"

readSealed : String -> <IO> Option String
readSealed path = match map (splitOnce "\n") (readFile path)
  Ok (Some (digest, text)) if sha256Hex text == digest => Some text
  _ => None

-- The digest of the IR of the unit keyed [key].
irDigestPath : UnitStore -> String -> String
irDigestPath store key = "\{store.storeDir}/\{key}.sum"

-- The names the lowering of the unit keyed [key] read.
readsPath : UnitStore -> String -> String
readsPath store key = "\{store.storeDir}/\{key}.reads"

-- Whether [state] holds what every unit [mid] sees tells by name: a key made
-- without one of them would say that what it tells is told by none.
knowsBodies : UnitRun -> UnitState -> String -> Bool
knowsBodies run state mid =
  all
    (other => other == mid || omHasKey other state.stBodyUnits)
    (omKeys (optionOr omEmpty (omLookup mid run.runClosures)))

-- The key of the unit [mid] whose weak key is [weak], when the store holds a
-- lowering under it whose every read has the answer it had: the first such
-- among the keys the unit was last stored under.
heldKey : UnitRun -> UnitState -> String -> Option String -> <IO> Option String
heldKey run state mid weak = match (
  run.runStore,
  weak,
  knowsBodies run state mid,
)
  (Some store, Some w, True) => match readFile (candidatesPath store w)
    Ok text => find (isHeld store w (answerTo run state mid)) (fileLines text)
    Err _ => None
  _ => None

-- Whether the store holds under [candidate] a lowering of the unit whose weak
-- key is [weak], each of whose reads has the answer [answer] gives it.
isHeld : UnitStore -> String -> (String -> String) -> String -> <IO> Bool
isHeld store weak answer candidate =
  match readSealed (readsPath store candidate)
    Some reads => strongKey weak (fileLines reads) answer == candidate
    None => False

-- The key `heldKey` finds for the unit [mid], or else the one the process of
-- this run that claimed it left beside its claim (`attempt`).  The keys under a
-- weak key are one file, which a build of another tree writes too; a key lost
-- from it must not leave the processes that wait on the claim with nothing to
-- find.
claimedKey : UnitRun ->
  String ->
  UnitState ->
  String ->
  Option String ->
  <IO> Option String
claimedKey run claims state mid weak = match heldKey run state mid weak
  Some key => Some key
  None => match (run.runStore, weak, knowsBodies run state mid)
    (Some store, Some w, True) => match readFile (claimKeyPath claims w)
      Ok key if isHeld store w (answerTo run state mid) key => Some key
      _ => None
    _ => None

claimKeyPath : String -> String -> String
claimKeyPath claims weak = "\{claims}/\{weak}.key"

fileLines : String -> List String
fileLines text = filter (/= "") (lines text)

-- The interface digest of the unit [mid]: the digest of everything a unit that
-- sees it is lowered from, except what it tells by name (`namedItems`,
-- `headItems`, `toldDecls`).  That is its rows without those ([rowsText],
-- `restRows`), its emitter facts without those ([factsText]), the ids the
-- program gives its file and its types but those in [headless], which tell
-- theirs by name (`toldDecls`), and its declarations as another module
-- reads them without the signatures and the constructors that stand alone
-- ([observed]).  The bodies [observed] keeps are read against the signatures,
-- the constructors and the fields of the names in them, so the digest holds
-- the answer the unit gets for each read of those ([mentioned]).
restDigest : UnitRun ->
  String ->
  List Decl ->
  String ->
  String ->
  String ->
  List String ->
  OrdMap Unit ->
  String
restDigest run mid decls rowsText factsText observed mentioned headless =
  sha256Hex
    (joinNl
      (identityRowsBut headless run.runIdentity run.runFiles mid decls
        ++ [sha256Hex rowsText, sha256Hex factsText, sha256Hex observed]
        ++ mentioned))

-- What a stored unit tells the units that see it, for their keys: its
-- interface digest, and the digest of each thing it tells by name, under the
-- name a reader asks by (`functionRead` and the reads beside it).
data Handed = Handed {
  handedDigest : String,
  handedBodies : List (String, String),
}

handedText : Handed -> String
handedText handed =
  joinNl
      (handed.handedDigest
        :: map ((name, digest) => "\{name}\t\{digest}") handed.handedBodies)
    ++ "\n"

handedOf : String -> Handed
handedOf text = match fileLines text
  digest :: rest => Handed {
    handedDigest = digest,
    handedBodies =
      filterMap
        (line => match split "\t" line
          [name, body] => Some (name, body)
          _ => None)
        rest,
  }
  [] => Handed { handedDigest = "", handedBodies = [] }

-- [rows] with no body.
bodilessRows : UnitRows -> UnitRows
bodilessRows rows = { rows | urBinds = [], urEntries = [], urBinders = [] }

noRows : UnitRows
noRows = UnitRows {
  urBindings = [],
  urInstances = [],
  urUnfoldings = [],
  urBinds = [],
  urEntries = [],
  urBinders = [],
}

-- Whether [name] is a Core name of module [mid]: the module's id encoded, then
-- the name it declares.  No other module makes such a name, so a unit that
-- reads what is told of one reads its owner.  `core` tells nothing by name:
-- lowering names its functions whatever the program holds
-- (`ir.core_ir_lower.siteTrapCalls`).
ownedBy : String -> String -> Bool
ownedBy mid =
  if mid == "core" then
    _ => False
  else
    let prefix = encodePair mid ""
    name => startsWith prefix name

-- Whether the unit of module [mid] tells what it holds under [name] by that
-- name (`namedItems`): a Core name of the module, and the name of a copy a
-- pass made (`isCopyName`).  A unit that names such a copy holds it in its own
-- program, so it reads it as it reads any other name (`namesRead`); told with
-- the rest, a copy an edited body gains or loses would hand every unit that
-- sees the module something else.  A row under any other name is told with
-- the rest, and so is all `core` tells.
toldByName : String -> String -> Bool
toldByName mid =
  if mid == "core" then
    _ => False
  else
    let own = ownedBy mid
    name => own name || isCopyName name

-- Whether [name] has the shape of the name of a copy a pass made: no source
-- writes a `$`, and no module owns the name.  A local a pass named has the
-- shape too, and no unit tells anything under it.
isCopyName : String -> Bool
isCopyName name = contains "$" name && not (isOwnedName name)

-- Whether [name] has the shape of a Core name some module owns.
isOwnedName : String -> Bool
isOwnedName name = startsWith "m" name && contains "__" name

-- The name a module declares, of the Core name it gives it.
bareName : String -> String
bareName name =
  if startsWith "m" name then match stringIndexOf "__" name
    Some at => stringSlice (at + 2) (stringLength name) name
    None => name
  else
    name

-- [rows] without the bodies and without the rows `namedItems` tells by name:
-- what an interface digest is taken over.
restRows : (String -> Bool) -> UnitRows -> UnitRows
restRows owned rows =
  let bodiless = bodilessRows rows
  { bodiless |
    urBindings =
      filter ((row : LinkedBinding) => not (owned row.lbName)) rows.urBindings,
    urUnfoldings =
      filter
        ((row : LinkedUnfolding) => match row.luTarget
          TopLevel name => not (owned name)
          ImplEntry _ _ => True)
        rows.urUnfoldings,
  }

-- What a unit tells of each function and value [owned] holds
-- (`toldByName`), under `rowRead`: its binding row, its unfolding and its emitter facts; and of each
-- symbol it exports, under `symbolRead`: its prototype.  A unit is lowered
-- against the row and the facts of a name where its program holds the name,
-- and declares a symbol where its text names it.
namedItems : (String -> Bool) -> UnitRows -> UnitFacts -> List (String, String)
namedItems owned rows told =
  let bindings =
    fold
      (acc (row : LinkedBinding) =>
        if owned row.lbName then
          omInsert
            row.lbName
            (optionOr [] (omLookup row.lbName acc) ++ [row])
            acc
        else
          acc)
      omEmpty
      rows.urBindings
  let unfoldings =
    fold
      (acc (row : LinkedUnfolding) => match row.luTarget
        TopLevel name if owned name =>
          omInsert name (optionOr [] (omLookup name acc) ++ [row]) acc
        _ => acc)
      omEmpty
      rows.urUnfoldings
  let (named, symbols) = namedUnitFacts owned told
  let facts = omFromPairs named omEmpty
  let names =
    omKeys
      (omFromNames
        (omKeys bindings ++ omKeys unfoldings ++ map fst named)
        omEmpty)
  map
      (name => (
        rowRead name,
        sha256Hex
          (joinNl [
            encodeUnitRows { noRows |
              urBindings = optionOr [] (omLookup name bindings),
              urUnfoldings = optionOr [] (omLookup name unfoldings),
            },
            optionOr "" (omLookup name facts),
          ]),
      ))
      names
    ++ map ((symbol, text) => (symbolRead symbol, sha256Hex text)) symbols

-- The unfoldings of the unit of module [mid] by the head each forwards to,
-- under `headRead`.  A unit's local binder that spells a head is renamed
-- (`ir.core_opt_unfold.renameCapturingLocals`), so a unit is lowered against
-- the unfoldings that forward to each name one of its binders spells.  `core`
-- tells its unfoldings with the rest.
headItems : String -> UnitRows -> List (String, String)
headItems mid rows =
  if mid == "core" then
    []
  else
    let byHead =
      fold
        (acc (row : LinkedUnfolding) =>
          fold
            (inner head =>
              omInsert head (optionOr [] (omLookup head inner) ++ [row]) inner)
            acc
            (tableHeadNames (Some row.luUnfolding)))
        omEmpty
        rows.urUnfoldings
    map
      (head => (
        headRead head,
        sha256Hex
          (encodeUnitRows { noRows |
            urUnfoldings = optionOr [] (omLookup head byHead),
          }),
      ))
      (omKeys byHead)

-- The declarations of module [mid] as another module reads them, in three
-- parts: what stands alone, the text of the rest, and the reads of the names
-- the bodies in the rest are checked against
-- (`frontend.observed_decls.observedParts`).  A signature that stands alone
-- is told under `signatureRead` of the name the module declares, and a type
-- whose constructors do under each constructor and each field: two types of
-- a module may share a field's name, and a unit that writes the name reads
-- both.  Every such type tells them under `heldRead`, for the units whose
-- programs hold one.  A type exported with its constructors tells them under
-- `typeRead` too, for the units whose source writes one: the source of
-- another module can name no constructor or field of any other type.  A type
-- whose head stands alone with its constructors (`TypedPart.tpHeadless`) tells
-- them under `typeRead` of its own name as well when it is exported, for the
-- units whose source writes that, and with them the id the program gives it:
-- the rest holds nothing of such a type (`headless`).  `core` has nothing
-- that stands alone.  No text here holds a binder
-- id: an ordinal counts what the process gave out before, and a prelude id
-- names no module for `frontend.observed_decls` to know it by.
toldDecls : UnitRun ->
  String ->
  List Decl ->
  (List (String, String), String, List String, OrdMap Unit)
toldDecls run mid decls0 =
  let decls = mapTreeIds (_ => noBinderId) (_ => unminted) decls0
  if mid == "core" then
    ([], observedDecls omEmpty mid decls, [], omEmpty)
  else
    let parts : ObservedParts = observedParts run.runBrought omEmpty mid decls
    -- The program plans a type's id under its dispatch word.
    let words =
      fold
        (acc decl => match (typeName decl, buildCtorToType [decl])
          (Some name, (_, word) :: _) => omInsert name word acc
          _ => acc)
        omEmpty
        decls
    let wordOf = (part : TypedPart) => optionOr "" (omLookup part.tpType words)
    let typed =
      shown =>
        flatMap
          ((part : TypedPart) =>
            let digest =
              if part.tpHeadless then
                sha256Hex
                  (joinNl [
                    part.tpText,
                    debug (omLookup (wordOf part) run.runIdentity.types),
                  ])
              else
                sha256Hex part.tpText
            let names =
              if not shown then
                part.tpNames
              else if part.tpShown then
                map bareName part.tpNames
              else
                []
            let named =
              if shown && part.tpHeadless && part.tpExported then
                [bareName part.tpType]
              else
                []
            map
              (name => (name, digest))
              (omKeys (omFromNames (named ++ names) omEmpty)))
          parts.opTyped
    (
      map
          ((name, text) => (signatureRead (bareName name), sha256Hex text))
          parts.opSigned
        ++ toldUnder typeRead (typed True)
        ++ toldUnder heldRead (typed False),
      parts.opRest,
      map
          signatureRead
          (omKeys (omFromNames (map bareName parts.opMentions) omEmpty))
        ++ map
          typeRead
          (omKeys (omFromNames (map bareName parts.opWords) omEmpty)),
      omFromNames
        (filterMap
          ((part : TypedPart) =>
            if part.tpHeadless then Some (wordOf part) else None)
          parts.opTyped)
        omEmpty,
    )

-- One digest for each name of [items], under [read] of the name: the digest
-- a name has alone, and the digest of all it has in order otherwise.
toldUnder : (String -> String) -> List (String, String) -> List (String, String)
toldUnder read items =
  let byName =
    fold
      (acc (name, digest) =>
        omInsert name (digest :: optionOr [] (omLookup name acc)) acc)
      omEmpty
      items
  map
    (name => (
      read name,
      match optionOr [] (omLookup name byName)
        [one] => one
        several => sha256Hex (joinNl (reverse several)),
    ))
    (omKeys byName)

-- The digest of each body [rows] expose, under the name a reader asks by: a
-- function's alone, an instance's entries of one method together.  Each is
-- taken over the body and the rows of the binders it carries, numbered as the
-- body meets them (`canonical`), so an edit to one body moves no other's
-- digest.
bodyDigests : UnitRows -> List (String, String)
bodyDigests rows =
  let byOrdinal =
    fold
      (acc (row : BinderRow) => match row.brId
        BinderId _ n => BM.insert n row acc)
      BM.empty
      rows.urBinders
  let digest binds entries =
    sha256Hex
      (encodeUnitRows
        (canonical UnitRows {
          urBindings = [],
          urInstances = [],
          urUnfoldings = [],
          urBinds = binds,
          urEntries = entries,
          urBinders =
            filterMap
              ((BinderId _ n) => BM.get n byOrdinal)
              (bodyBinderIds binds entries),
        }))
  let named =
    fold
      (acc bind =>
        let name = bindName bind
        omInsert name (optionOr [] (omLookup name acc) ++ [bind]) acc)
      omEmpty
      rows.urBinds
  let groups =
    fold
      (acc ent =>
        let key = entryArityKey (entryMethod ent) (entryKey ent)
        omInsert key (optionOr [] (omLookup key acc) ++ [ent]) acc)
      omEmpty
      rows.urEntries
  map
      (name =>
        (functionRead name, digest (optionOr [] (omLookup name named)) []))
      (omKeys named)
    ++ map
      (key => (entryRead key, digest [] (optionOr [] (omLookup key groups))))
      (omKeys groups)

-- The ids [identity] gives the types module [mid] declares and its file.
identityRows : PackageIdentity ->
  OrdMap String ->
  String ->
  List Decl ->
  List String
identityRows = identityRowsBut omEmpty

-- `identityRows` without the types [left] holds.
identityRowsBut : OrdMap Unit ->
  PackageIdentity ->
  OrdMap String ->
  String ->
  List Decl ->
  List String
identityRowsBut left identity files mid decls =
  let numbered =
    table name => "\{name}=\{debug (optionOr 0 (omLookup name table))}"
  map
      (numbered identity.types)
      (filter
        (name => not (omHasKey name left))
        (sort (omKeys (omFromNames (map snd (buildCtorToType decls)) omEmpty))))
    ++ (match omLookup mid files
      Some file => [numbered identity.files file]
      None => [])

-- What a run's configuration says to a key.  A unit is keyed by what its IR
-- depends on, and the record of a program by that and by whether the entry is
-- baked with the program's profile: the entry's unit alone holds a profile,
-- and the store keeps no entry.  So a program built to hold itself reads the
-- units a program built without a profile left, and its record is another.
data KeyConfig = KeyConfig { kcUnit : String, kcProgram : String }

-- The configuration of a run whose units are keyed by [unit] and whose entry
-- is emitted under the profile request [confine].
keyConfigOf : String -> String -> KeyConfig
keyConfigOf unit confine =
  KeyConfig { kcUnit = unit, kcProgram = joinNl [unit, confine] }

-- [keyConfig] for a run of the same units that bakes no profile.
unconfined : KeyConfig -> KeyConfig
unconfined keyConfig = keyConfigOf keyConfig.kcUnit ""

configOf : PassConfig -> <IO> KeyConfig
configOf config =
  keyConfigOf (configText config) (optionOr "" (getEnv confineEmitEnv))

-- What of a run's configuration a unit's IR depends on, as text.  The entry's
-- path is not in it: the emitter names it in its own errors alone, and a key
-- with a path in it would be one tree's.
configText : PassConfig -> <IO> String
configText config = joinNl [
  debug config.interpreted,
  debug config.jitted,
  join "," config.noInline,
  join "," (config.dumpAfter ++ ["region sites"] ++ config.regionFunctions),
  optionOr "" (getEnv "MEDAKA_UNIT_BODIES"),
  optionOr "" (getEnv "MEDAKA_UNIT_BODY_LIMIT"),
  optionOr "" (getEnv "MEDAKA_UNIT_SITES"),
  optionOr "" (getEnv "MEDAKA_UNIT_HIDE"),
  optionOr "" (getEnv targetProfileEnv),
  optionOr "" (getEnv "MEDAKA_EMISSION_DESTINATION"),
  optionOr "" (getEnv "MEDAKA_MANIFEST_MATRIX_DIR"),
  optionOr "" (getEnv "MEDAKA_MANIFEST_VICTIM"),
]

-- The files of the unit keyed [key]: its IR, its rows, its emitter facts and
-- what it tells the units that see it (`Handed`).
storedFiles : UnitStore -> String -> (String, String, String, String)
storedFiles store key =
  let stem = "\{store.storeDir}/\{key}"
  ("\{stem}.ll", "\{stem}.rows", "\{stem}.facts", "\{stem}.iface")

-- What the unit keyed [key] keeps to itself (`Kept`).
keptPath : UnitStore -> String -> String
keptPath store key = "\{store.storeDir}/\{key}.kept"

-- The IR file of the unit keyed [key] and what it tells the units that see
-- it, when the store holds all of the unit undamaged but for its IR.
storedUnit : UnitRun -> Option String -> <IO> Option (String, Handed)
storedUnit run key = match (run.runStore, key)
  (Some store, Some k) =>
    let (ll, rows, facts, iface) = storedFiles store k
    if fileExists ll
      && fileExists (irDigestPath store k)
      && fileExists (keptPath store k)
      && isSome (readSealed rows)
      && isSome (readSealed facts) then
      map (text => (ll, handedOf text)) (readSealed iface)
    else
      None
  _ => None

-- What the stored unit keyed [key] hands on.
readStored : UnitStore -> String -> <IO> Result String UnitOut
readStored store key =
  let (_, rowsPath, factsPath, _) = storedFiles store key
  match (readSealed rowsPath, readSealed factsPath)
    (Some rowsText, Some factsText) => match (
      decodeUnitRows rowsText,
      decodeUnitFacts factsText,
    )
      (Ok rows, Ok facts) => Ok UnitOut {
        outRows = freshened rows,
        outFacts = facts,
      }
      (Err why, _) => Err "\{rowsPath}: \{why}"
      (_, Err why) => Err "\{factsPath}: \{why}"
    _ => Err "\{rowsPath}: unreadable"

-- ── what a unit keeps to itself ─────────────────────────────

-- What the unit of a module holds of the bindings it hides (`hiddenOf`): the
-- row and the emitter facts of each.  A unit that sees the module can name
-- none of them, with two exceptions.  The module's test sibling names every
-- one (`foo_test.mdk` beside `foo.mdk`), and a unit that sees the sibling may
-- take a body from it that does.  Each of those is lowered against this
-- beside what the unit hands on (`privyTo`), and is keyed on all of it
-- (`keptRead`).  So a module has one unit, whether the program holds its
-- sibling or not, and a test of a module is linked from the units its build
-- made.
data Kept = Kept { keptRows : List LinkedBinding, keptFacts : UnitFacts }

keptText : Kept -> String
keptText kept =
  encodeStream
    "mdkkept1"
    (wKept
      (encodeUnitRows { noRows |
        urBindings = kept.keptRows,
      })
      (encodeUnitFacts kept.keptFacts))

wKept : String -> String -> Writer -> Unit
wKept rowsText factsText w =
  wStr w rowsText
  wStr w factsText

rKept : Reader -> (String, String)
rKept r =
  let rowsText = rStr r
  let factsText = rStr r
  (rowsText, factsText)

keptOf : String -> Result String Kept
keptOf text = do
  (rowsText, factsText) <- decodeStream "mdkkept1" rKept text
  rows <- decodeUnitRows rowsText
  facts <- decodeUnitFacts factsText
  Ok Kept { keptRows = rows.urBindings, keptFacts = facts }

-- The digest a unit is keyed on for what the unit of module [mid] keeps,
-- [text], and for the declarations [decls] of the module as its sibling reads
-- them: every one, exported or not.
keptDigest : String -> List Decl -> String -> String
keptDigest mid decls text =
  let whole =
    observedDecls
      (omFromNames ["\{mid}_test"] omEmpty)
      mid
      (mapTreeIds (_ => noBinderId) (_ => unminted) decls)
  sha256Hex (joinNl [sha256Hex whole, sha256Hex text])

-- [out], which a unit hands on, with what it keeps.
withKept : Kept -> UnitOut -> UnitOut
withKept kept out =
  let rows = out.outRows
  UnitOut {
    outRows = { rows | urBindings = rows.urBindings ++ kept.keptRows },
    outFacts = mergedUnitFacts [out.outFacts, kept.keptFacts],
  }

-- The modules each of the units [mids] is lowered against the kept part of,
-- for those that have any: the subject of each test sibling of [pairs] the
-- unit is, or sees among [closures], when it sees the subject too.  `core`
-- hides nothing.
privyTo : List SiblingPair ->
  OrdMap (OrdMap Unit) ->
  List String ->
  OrdMap (List String)
privyTo pairs closures mids =
  fold
    (acc mid =>
      let seen = optionOr omEmpty (omLookup mid closures)
      let subjects =
        filterMap
          ((pair : SiblingPair) =>
            if pair.spSubject /= "core"
              && pair.spSubject /= mid
              && omHasKey pair.spSubject seen
              && (pair.spSibling == mid || omHasKey pair.spSibling seen) then
              Some pair.spSubject
            else
              None)
          pairs
      if isEmpty subjects then
        acc
      else
        omInsert mid (omKeys (omFromNames subjects omEmpty)) acc)
    omEmpty
    mids

subjectsOf : OrdMap (List String) -> OrdMap Unit
subjectsOf privy = omFromNames (flatMap snd (BM.entries privy)) omEmpty

-- ── the run ──────────────────────────────────────────────────────────────────

-- What every unit of one emission is emitted against.
data UnitRun = UnitRun {
  runDir : String,
  runRequirement : ManifestRequirement,
  -- the profile the entry's unit is baked with (`driver.confine_profile`)
  runProfile : Option String,
  runConfig : PassConfig,
  runDomain : RuntimeExternDomain,
  runSource : String,
  runUnits : List (String, List Decl),
  runEntry : String,
  runIdentity : PackageIdentity,
  runClosures : OrdMap (OrdMap Unit),
  -- The units by the size of their closure and then by id, which puts a module
  -- after everything it imports.
  runSorted : List (String, List Decl),
  runStore : Option UnitStore,
  runKeyConfig : KeyConfig,
  runFiles : OrdMap String,
  runBodyLimit : Option Int,
  -- What `runIdentity` was planned over: the program's type names, and each
  -- module's file.
  runTypeNames : List String,
  runFileList : List (String, String),
  -- Each module as the loader parsed it, for the record's surface digests.
  runParsed : List (String, List Decl),
  -- The modules each unit is lowered against the kept part of (`privyTo`).
  runPrivy : OrdMap (List String),
  -- The modules some unit is.
  runSubjects : OrdMap Unit,
  -- What a `T(..)` member of an import brings (`broughtNames`), by the
  -- names the units' declarations hold and by those the loader parsed.
  runBrought : OrdMap (List String),
  runBroughtParsed : OrdMap (List String),
}

-- Where a run stands: what each unit lowered or read back hands on, the key of
-- each unit the store holds, served or lowered here, the interface digest of
-- each of them, the program's facts with the binder rows of the units read
-- back, and the IR file of each unit but the entry's, last first.
data UnitState = UnitState {
  stOuts : OrdMap UnitOut,
  -- what each unit of `UnitRun.runSubjects` lowered or read back keeps
  stKept : OrdMap Kept,
  stStored : OrdMap String,
  stIfaces : OrdMap String,
  -- the unit and the digest of each body a unit of `stBodyUnits` exposes, by
  -- the name a reader asks by
  stBodies : OrdMap (String, String),
  -- the units that answer each shared read (`isShared`), with their digests
  stShared : OrdMap (OrdMap String),
  stBodyUnits : OrdMap Unit,
  stFacts : ProgramFacts,
  stFiles : List String,
  -- the entry's IR, once lowered, and the bodies its lowering asked for
  stEntry : String,
  stEntryReads : List String,
}

-- [state] with the stored unit [mid] under [key] telling [handed].
withStored : String -> String -> Handed -> UnitState -> UnitState
withStored mid key handed state = withHanded mid handed { state |
  stStored = omInsert mid key state.stStored,
}

withHanded : String -> Handed -> UnitState -> UnitState
withHanded mid handed state = { state |
  stIfaces = omInsert mid handed.handedDigest state.stIfaces,
  stBodies =
    fold
      (acc (name, digest) =>
        if isShared name then acc else omInsert name (mid, digest) acc)
      state.stBodies
      handed.handedBodies,
  stShared =
    fold
      (acc (name, digest) =>
        if isShared name then
          omInsert
            name
            (omInsert mid digest (optionOr omEmpty (omLookup name acc)))
            acc
        else
          acc)
      state.stShared
      handed.handedBodies,
  stBodyUnits = omInsert mid () state.stBodyUnits,
}

-- [state] with what each of the stored units [mids] tells by name, where it
-- has not read that yet.  A unit whose file does not read stays unknown, and no key is
-- made over it (`knowsBodies`).
withBodiesOf : UnitRun -> List String -> UnitState -> <IO> UnitState
withBodiesOf _ [] state = state
withBodiesOf run (mid :: rest) state = match (
  run.runStore,
  omLookup mid state.stStored,
)
  (Some store, Some key) if not (omHasKey mid state.stBodyUnits) =>
    let (_, _, _, iface) = storedFiles store key
    match readSealed iface
      Some text =>
        let known = withHanded mid (handedOf text) state
        -- the record gave this unit's interface digest
        withBodiesOf run rest { known | stIfaces = state.stIfaces }
      None => withBodiesOf run rest state
  _ => withBodiesOf run rest state

-- Emit the program [units] a unit at a time: the entry's unit, the last, on
-- stdout, and every other as a file that `<dir>/manifest` lists, a path a
-- line, in the order given.  Without a [store] the files are `<dir>/u<n>.ll`.
-- [requirement] is the entry's manifest requirement, [profile] the profile the
-- program holds itself to, when it holds itself, [srcName] its source path,
-- [files] the path the trap sites of each module carry and [parsed] each
-- module as the loader parsed it.
export
emitUnits : String ->
  Option UnitStore ->
  ManifestRequirement ->
  Option String ->
  PassConfig ->
  RuntimeExternDomain ->
  ProgramFacts ->
  String ->
  List (String, String) ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  <IO, FFI "c"> Unit
emitUnits dir store requirement profile config domain facts srcName files parsed units =
  let entry = match reverse units
    (mid, _) :: _ => mid
    [] => ""
  let typeNames = map snd (buildCtorToType (flatMap snd units))
  let keyConfig = configOf config
  let bodyLimit = bodyLimitOfEnv ()
  match planNamedIdentity typeNames (map snd files)
    None => refuse "units: the program has more types or files than ids"
    Some identity =>
      let closures = importClosures entry units
      let privy = privyTo facts.pfSibling closures (map fst units)
      let run = UnitRun {
        runDir = dir,
        runRequirement = requirement,
        runProfile = profile,
        -- The pass lint does not read linked rows, so it would refuse every
        -- reference to another unit.
        runConfig = { config | wholeProgram = False, lint = LintNever },
        runDomain = domain,
        runSource = srcName,
        runUnits = units,
        runEntry = entry,
        runIdentity = identity,
        runClosures = closures,
        runSorted =
          sortOn
            ((mid, _) =>
              (omSize (optionOr omEmpty (omLookup mid closures)), mid))
            units,
        runStore = store,
        runKeyConfig = keyConfig,
        runFiles =
          fold (acc (mid, file) => omInsert mid file acc) omEmpty files,
        runBodyLimit = bodyLimit,
        runTypeNames = typeNames,
        runFileList = files,
        runParsed = parsed,
        runPrivy = privy,
        runSubjects = subjectsOf privy,
        runBrought = broughtNames units,
        runBroughtParsed = broughtNames parsed,
      }
      let start = UnitState {
        stOuts = omEmpty,
        stKept = omEmpty,
        stStored = omEmpty,
        stIfaces = omEmpty,
        stBodies = omEmpty,
        stShared = omEmpty,
        stBodyUnits = omEmpty,
        stFacts = facts,
        stFiles = [],
        stEntry = "",
        stEntryReads = [],
      }
      let jobs = unitJobs ()
      let filled =
        if jobs > 1 && isSome store && not (isRoundTrip ()) then
          fillStore run jobs (filter ((mid, _) => mid /= entry) units) start
        else
          start
      emitFrom run 0 units filled

-- ── lowering in several processes ────────────────────────────────────────────

-- The runtime's process primitives for the driver (`runtime/medaka_rt.c`): a
-- fork that keeps the collector sound; whether a process this one made has
-- failed or, in a made process, its maker is gone, asked without waiting and
-- after waiting for every made process; and an exit that runs no handler.
extern medakaUnitFork : Unit -> <FFI "c"> Int
extern medakaUnitFailed : Unit -> <FFI "c"> Int
extern medakaUnitJoin : Unit -> <FFI "c"> Int
extern medakaUnitExit : Int -> <FFI "c"> Unit
-- A fork for an attempt the maker can go on without, whose standard output
-- goes nowhere and whose standard error goes to the file named, and the wait
-- for it: 0 when it ended with status 0.
extern medakaUnitTryTo : String -> <FFI "c"> Int
extern medakaUnitTried : Int -> <FFI "c"> Int

-- How many processes lower units at once: `MEDAKA_UNIT_JOBS`, one unless set.
unitJobs : Unit -> <IO> Int
unitJobs () = match getEnv "MEDAKA_UNIT_JOBS"
  Some text => max 1 (optionOr 1 (stringToInt text))
  None => 1

-- [state] once the store holds every unit of [pending] that can have a key,
-- each recorded as stored or lowered here.  The process forks [jobs] - 1
-- workers once, after the front end, and each of the [jobs] processes then
-- takes units the same way (`work`): a unit is ready when the process knows the
-- interface digest of every other unit it sees, and the process that makes its
-- claim directory under `<dir>/claims` lowers it into the store.  The others
-- find it there.  What a unit's files hold does not depend on the process that
-- wrote them, so the store ends as one process would have left it, and
-- `emitFrom` then finds every unit there.
fillStore : UnitRun ->
  Int ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> UnitState
fillStore run jobs pending state =
  let claims = "\{run.runDir}/claims.\{processIdRaw ()}"
  match makeDir claims
    -- with nowhere to claim a unit, `emitFrom` lowers them all
    Err _ => state
    Ok _ =>
      attempted (removeFile (missedPath run.runDir))
      let started =
        map (_ => startWorker run claims pending state) (range 1 jobs)
      let worked = work run claims pending state
      let joined = medakaUnitJoin ()
      match readFile (missedPath run.runDir)
        Ok mid => againWithBodies mid
        Err _ => ()
      if any (< 0) started || joined /= 0 then
        refuse "units: a lowering process failed"
        worked
      else
        each
          (claim =>
            -- a claim is a directory, and the key beside it a file
            attempted (removeFile "\{claims}/\{claim}")
            attempted (removeDir "\{claims}/\{claim}"))
          (resultOr [] (listDir claims))
        attempted (removeDir claims)
        -- `emitFrom` lists every unit's file as it finds it in the store
        { worked | stFiles = [] }

-- A removal in the claim directory, whose failure the run survives: what is
-- left behind is named by a pid, and no later run reads it.
attempted : Result String Unit -> Unit
attempted _ = ()

-- Start a process that takes units of [pending] as `work` does and leaves;
-- answers its pid, or a negative number when none started.
startWorker : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> Int
startWorker run claims pending state =
  let pid = medakaUnitFork ()
  if pid == 0 then
    let _ = work run claims pending state
    medakaUnitExit 0
    0
  else
    pid

-- One pass over [pending], then again over what it left, until nothing is
-- left that this process or another can still store.  When a pass gets nowhere,
-- the process sleeps until the store holds a unit another process claimed.
work : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> UnitState
work run claims pending0 state0 = go pending0 state0
  where
    go [] state = state
    go pending state =
      let pass = fold (attempt run claims) (Pass state [] [] False) pending
      if pass.passMoved then
        go (reverse pass.passLeft) pass.passState
      else match pass.passWaiting
        [] => pass.passState
        waiting =>
          awaitStored run claims pass.passState waiting
          go (reverse pass.passLeft) pass.passState

-- What one pass over the pending units made of them.
data Pass = Pass {
  passState : UnitState,
  -- the units the pass could not settle, last first
  passLeft : List (String, List Decl),
  -- those of them another process claimed, with their weak keys
  passWaiting : List (String, String),
  -- whether the pass stored, lowered or dropped a unit
  passMoved : Bool,
}

attempt : UnitRun -> String -> Pass -> (String, List Decl) -> <IO> Pass
attempt run claims pass (mid, decls) =
  let state = pass.passState
  let others =
    filter (/= mid) (omKeys (optionOr omEmpty (omLookup mid run.runClosures)))
  if not (all (other => omHasKey other state.stIfaces) others) then
    { pass | passLeft = (mid, decls) :: pass.passLeft }
  else
    let weak = weakKey run state mid decls
    let key = claimedKey run claims state mid weak
    match (storedUnit run key, key, weak)
      (_, _, None) => { pass | passMoved = True }
      (Some (_, handed), Some k, _) => { pass |
        passMoved = True,
        passState = withStored mid k handed state,
      }
      -- A unit handed on without its bodies cannot be lowered here: the
      -- pass drops it and says so, and the run starts again (`fillStore`).
      (_, _, Some _) if any hasHeadBody decls =>
        attempted (writeFile (missedPath run.runDir) mid)
        { pass | passMoved = True }
      -- One process lowers a unit under a weak key: the claim is the weak key.
      (_, _, Some w) => match makeDir "\{claims}/\{w}"
        Err _ => { pass |
          passLeft = (mid, decls) :: pass.passLeft,
          passWaiting = (mid, w) :: pass.passWaiting,
        }
        Ok _ =>
          let visible = visibleTo run mid
          match readFor run mid visible state
            Err why =>
              refuse "unit \{mid}: \{why}"
              pass
            Ok ready =>
              let after = Ref ready
              lowerOne
                run
                None
                (mid, decls)
                visible
                weak
                (lowered => after := lowered)
                ready
              match omLookup mid after.value.stStored
                Some stored =>
                  attempted (writeFile (claimKeyPath claims w) stored)
                None => ()
              { pass | passMoved = True, passState = after.value }

-- Sleep until the store holds one of the [waiting] units, each claimed by
-- another process, under a key [state] makes for it.  A process leaves when
-- one it made has failed or the one that made it is gone, since the claim it
-- waits on may never be stored; the one that made the others is the one that
-- says so.
awaitStored : UnitRun ->
  String ->
  UnitState ->
  List (String, String) ->
  <IO, FFI "c"> Unit
awaitStored run claims state waiting = poll ()
  where
    poll () =
      if any
        ((mid, weak) =>
          isSome (storedUnit run (claimedKey run claims state mid (Some weak))))
        waiting then
        ()
      else match medakaUnitFailed ()
        0 =>
          sleepMs 5
          poll ()
        2 => medakaUnitExit 1
        _ => refuse "units: a lowering process failed"

refuse : String -> <IO> Unit
refuse message =
  ePutStrLn message
  stageExit 2

-- Where a filling pass names a unit it was handed without its bodies and did
-- not find in the store.
missedPath : String -> String
missedPath dir = "\{dir}/heads.missed"

-- The run was handed the module [mid] without its bodies (`bodiesWanted`), and
-- the store does not hold its unit: the record that said it would is of another
-- state of the store or of the program's types.  Nothing is on standard output
-- yet, since the entry's unit is the last, so the emission is run again in a
-- process that holds every body, and this one ends as that one did.  This
-- one's front end has written the program's warnings, so that one is told to
-- write none (`emitWarnedEnv`).
againWithBodies : String -> <IO> Unit
againWithBodies mid =
  againWith
    ["\{headsEnv}=0", "\{emitWarnedEnv}=1"]
    "units: the store does not hold the unit of \{mid}, which was handed on without its bodies; the program is emitted again with every body"

-- `againWithBodies` before the front end ran: the module store will not serve
-- the module [mid], which was handed on as its heads
-- (`entries.entry_support.stubbedOf`), so the drive would have to check a
-- module it holds no body of.  No warning is written yet.
export
againUnserved : String -> <IO> Unit
againUnserved mid =
  againWith
    ["\{headsEnv}=0"]
    "units: the module store does not serve \{mid}, which was handed on as its heads; the program is emitted again with every body"

-- Run this emission again under the settings [env], after saying [why], and
-- end as that run ended.  The emission of a test's probe says why only under
-- `MEDAKA_PERF`: a test run prints nothing else of its probe's build.
againWith : List String -> String -> <IO> Unit
againWith env why =
  if not (standsIn ()) || perfEnabled () then ePutStrLn why
  let again = runCommand "/usr/bin/env" (env ++ (executablePath () :: args ()))
  match again
    Ok (code, out, err) =>
      ePutStr err
      putStr out
      stageExit code
    Err why => refuse "units: the emission could not be run again: \{why}"

-- Whether this emission is of a `medaka test` scratch program, one of whose
-- modules stands for a test file under another id.
export
standsIn : Unit -> <IO> Bool
standsIn () =
  isSome (getEnv siblingTargetEnv)
    || optionOr "" (getEnv siblingStandInsEnv) /= ""

-- `MEDAKA_UNIT_HEADS=0` hands every module on with its bodies.
headsEnv : String
headsEnv = "MEDAKA_UNIT_HEADS"

emitFrom : UnitRun -> Int -> List (String, List Decl) -> UnitState -> <IO> Unit
emitFrom run _ [] state =
  let listed = joinNl (reverse state.stFiles) ++ "\n"
  match writeFile "\{run.runDir}/manifest" listed
    Err reason => refuse "units: no manifest written: \{debug reason}"
    Ok _ => saveRecord run state
emitFrom run n ((mid, decls) :: rest) state =
  let weak = weakKey run state mid decls
  let key = heldKey run state mid weak
  match (storedUnit run key, key)
    (Some (file, handed), Some k) =>
      let found = withStored mid k handed state
      emitFrom run (n + 1) rest { found | stFiles = file :: found.stFiles }
    _ if any hasHeadBody decls => againWithBodies mid
    _ =>
      let visible = visibleTo run mid
      match readFor run mid visible state
        Err why => refuse "unit \{mid}: \{why}"
        Ok ready =>
          lowerOne
            run
            (Some n)
            (mid, decls)
            visible
            weak
            (emitFrom run (n + 1) rest)
            ready

-- The modules the unit [mid] sees: the prelude, the others by id, then itself.
-- The order is a function of which modules they are and of nothing else, so
-- an import added to one of them, which a unit that already saw the module it
-- names is not keyed on, leaves what the unit is lowered from as it was.  The
-- entry takes the load order, which is the order the initialisers run in.
visibleTo : UnitRun -> String -> List (String, List Decl)
visibleTo run mid =
  let seen = optionOr omEmpty (omLookup mid run.runClosures)
  if mid == run.runEntry then
    filter ((other, _) => omHasKey other seen) run.runUnits
  else
    let others =
      filter
        ((other, _) => other /= mid && other /= "core" && omHasKey other seen)
        run.runSorted
    filter ((other, _) => other == "core" && mid /= "core") run.runSorted
      ++ sortOn fst others
      ++ filter ((other, _) => other == mid) run.runSorted

-- [state] with what each of the units [mids] hands on, read from the store
-- where the run has not lowered or read it yet.
readBack : UnitRun -> List String -> UnitState -> <IO> Result String UnitState
readBack _ [] state = Ok state
readBack run (mid :: rest) state = match (
  run.runStore,
  omLookup mid state.stStored,
)
  (Some store, Some key) if not
    (omHasKey mid state.stOuts) => match readStored store key
    Err why => Err why
    Ok out => readBack run rest (withOut mid out state)
  _ => readBack run rest state

-- [state] with what the unit [mid] is lowered against of the units of
-- [visible]: what each hands on (`readBack`), and what each module of
-- `UnitRun.runPrivy` keeps.
readFor : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO> Result String UnitState
readFor run mid visible state = do
  ready <- readBack run (filter (/= mid) (map fst visible)) state
  readKept run (optionOr [] (omLookup mid run.runPrivy)) ready

readKept : UnitRun -> List String -> UnitState -> <IO> Result String UnitState
readKept _ [] state = Ok state
readKept run (subject :: rest) state =
  if omHasKey subject state.stKept then
    readKept run rest state
  else match (run.runStore, omLookup subject state.stStored)
    (Some store, Some key) => match readSealed (keptPath store key)
      None => Err "\{keptPath store key}: unreadable"
      Some text => match keptOf text
        Err why => Err "\{keptPath store key}: \{why}"
        Ok kept => readKept run rest { state |
          stKept = omInsert subject kept state.stKept,
        }
    _ => Err "nothing holds what the unit of \{subject} keeps"

-- [state] with the unit [mid] handing on [out], whose binders the program's
-- facts did not hold.
withOut : String -> UnitOut -> UnitState -> UnitState
withOut mid out state =
  let facts = state.stFacts
  { state |
    stOuts = omInsert mid out state.stOuts,
    stFacts = { facts |
      pfBinders = map (addBinderRows out.outRows.urBinders) facts.pfBinders,
    },
  }

-- The bindings, of those [names], that the unit of module [mid] hands on
-- nothing of: no row, no body, no unfolding and no emitter fact, so no unit
-- that sees it can call them, and a change to one of them alone leaves its
-- interface digest as it was.  Another unit can name a binding the module
-- exports, and one that something it reads mentions: a body the unit exposes
-- ([binds], [entries]), a forward ([unfoldings]) or the default of an interface
-- the module declares, which the unit of an impl that omits the method lowers
-- itself.  Every other binding is hidden: a private function nothing exposed
-- calls, and a copy the optimiser made for one.  Nothing is hidden in the
-- entry's unit, which no unit sees; in `core`, whose private functions lowering
-- names itself (`ir.core_ir_lower.siteTrapCalls`); or under
-- `MEDAKA_UNIT_HIDE=0`.  A test sibling of the module names its private
-- functions: it is lowered against what the unit keeps of them (`Kept`).
hiddenOf : UnitRun ->
  String ->
  List Decl ->
  List String ->
  List CBind ->
  List CImplEntry ->
  List LinkedUnfolding ->
  <IO> OrdMap Unit
hiddenOf run mid decls names binds entries unfoldings =
  if mid == run.runEntry
    || mid == "core"
    || getEnv "MEDAKA_UNIT_HIDE" == Some "0" then
    omEmpty
  else
    let bodies =
      fold
        (acc (CBind name clauses _ _) =>
          omInsert name (clausesRefs clauses) acc)
        omEmpty
        binds
    let forwards =
      fold
        (acc (row : LinkedUnfolding) => match row.luTarget
          TopLevel name =>
            omInsert name (tableHeadNames (Some row.luUnfolding)) acc
          ImplEntry _ _ => acc)
        omEmpty
        unfoldings
    let read =
      directIn nsValues decls
        ++ flatMap declRefs (filter isInterface decls)
        ++ flatMap
          (entry =>
            let (pats, body) = entryParts entry
            clausesRefs [CClause pats body])
          entries
        ++ flatMap
          ((row : LinkedUnfolding) => match row.luTarget
            ImplEntry _ _ => tableHeadNames (Some row.luUnfolding)
            TopLevel _ => [])
          unfoldings
    let told = toldNames bodies forwards read
    omFromNames (filter (name => not (omHasKey name told)) names) omEmpty

-- Each of [names] and every name the exposed body ([bodies]) or the forward
-- ([forwards]) of a name so found mentions.
toldNames : OrdMap (List String) ->
  OrdMap (List String) ->
  List String ->
  OrdMap Unit
toldNames bodies forwards names = go names omEmpty
  where
    go [] seen = seen
    go (name :: rest) seen =
      if omHasKey name seen then
        go rest seen
      else
        go
          (optionOr [] (omLookup name bodies)
            ++ optionOr [] (omLookup name forwards)
            ++ rest)
          (omInsert name () seen)

isInterface : Decl -> Bool
isInterface decl = match bareDecl decl
  DInterface { ... } => True
  _ => False

-- Whether a unit that hides [hidden] hands the unfolding [row] on.
toldUnfolding : OrdMap Unit -> LinkedUnfolding -> Bool
toldUnfolding hidden row = match row.luTarget
  TopLevel name => not (omHasKey name hidden)
  ImplEntry _ _ => True

-- [facts] with the extern declarations of the modules of [visible] and of no
-- other unit of the run.  A unit names no extern of a module it does not see,
-- and its IR declares every foreign function its facts hold: with the facts of
-- the whole program, a unit's IR would be a function of modules its key does
-- not hold.
seenFacts : UnitRun -> List (String, List Decl) -> ProgramFacts -> ProgramFacts
seenFacts run visible facts =
  let seen = omFromNames (map fst visible) omEmpty
  let units = omFromNames (map fst run.runUnits) omEmpty
  { facts |
    pfExternSources =
      map
        (filter ((source : ExternSource) =>
          omHasKey source.sourceModule seen
            || not (omHasKey source.sourceModule units)))
        facts.pfExternSources,
  }

-- What lowering a unit made, and what it read by name to make it.
data Lowering = Lowering {
  lwText : String,
  lwTold : UnitFacts,
  lwRows : UnitRows,
  lwKept : Kept,
  -- the functions and the entry keys whose bodies it asked for
  lwFunctions : List String,
  lwEntries : List String,
  -- the Core names of other modules it could have read a row of (`namesRead`)
  lwNames : List String,
  -- the symbols of other units its text declares
  lwSymbols : List String,
  -- the local binders the renaming pass asked about
  lwBinders : List String,
  -- the constructors, records and fields its programs hold, and the
  -- constructors the emitter read by their type, each as a module declares it
  lwTypes : List String,
}

-- Lower and emit the unit [mid], which sees [visible], against what the units
-- [imported] hand on.  A unit that cannot be emitted answers how to refuse it.
-- lint-disable-next-line rule-threaded-invariant
lowering : UnitRun ->
  String ->
  List Decl ->
  List (String, List Decl) ->
  UnitState ->
  List UnitOut ->
  <IO> Result (Unit -> <IO> Unit) Lowering
lowering run mid decls visible state imported =
  let foreign = mergedUnitFacts (map ((out : UnitOut) => out.outFacts) imported)
  let declarations = unitDeclarations mid visible
  let linked = notingReads (unitRows mid (rowsOver imported))
  let (lowered, optimised, initial) =
    lowerUnit
      linked
      run.runConfig
      (seenFacts run visible state.stFacts)
      declarations
  let (CProgram binds ctorArities ctorTypes impls contexts declFacts) = lowered
  let program =
    CProgram
      binds
      ctorArities
      ctorTypes
      (impls ++ unitImplHeads foreign)
      contexts
      declFacts
  let isEntry = mid == run.runEntry
  let (everyExposed, exposedEntries) = exposed run declarations optimised
  let everyUnfolding =
    unfoldingRows
      (noInlineFnNames declarations ++ run.runConfig.noInline)
      lowered
  let hidden =
    hiddenOf
      run
      mid
      decls
      (map bindName binds ++ map bindName everyExposed)
      everyExposed
      exposedEntries
      everyUnfolding
  let exposedBinds =
    filter (bind => not (omHasKey (bindName bind) hidden)) everyExposed
  let handed =
    sited
      mid
      exposedBinds
      exposedEntries
      (filter (toldUnfolding hidden) everyUnfolding)
  let input =
    withUnit
      isEntry
      foreign
      handed.sitedTables
      hidden
      (withSelfChecks
        False
        (withNoInlineFns
          (noInlineFnNames declarations)
          (withProgramProfile
            (if isEntry then run.runProfile else None)
            (makeEmitInput
              (if isEntry then run.runRequirement else RawUnchecked)
              run.runDomain
              (ctorFieldTypeNames declarations)
              0
              []
              []
              run.runSource))))
  let plan =
    buildEmitPlanWithIdentity LlvmBackend run.runDomain run.runIdentity program
  let clash = numTestClash (map entryKey (impls ++ unitImplHeads foreign))
  match (clash, strangers run plan)
    (Some instance, _) => Err (_ =>
      refuse
        "unit \{mid}: the instance \{instance} has the dictionary header of `Num Int`, which units tell apart by it; build the program whole")
    (_, names@(_ :: _)) =>
      Err (_ => refuse "unit \{mid}: no program-wide id for \{join ", " names}")
    _ => match emitUnit input plan program
      Err defects => Err (_ => refuseLlvmSymbolDefects "" defects)
      Ok emitted =>
        let ownPlan =
          buildEmitPlanWithIdentity
            LlvmBackend
            run.runDomain
            run.runIdentity
            lowered
        match planPackage ownPlan lowered
          Err defects => Err (_ => refuse "unit \{mid}: \{join "; " defects}")
          Ok described =>
            -- Read here, after every pass and the emitter have run.
            let (functions, entries) = bodyReads linked
            let (readBinds, readEntries) = bodiesRead linked
            let binders = bindersAsked linked
            Ok Lowering {
              lwText = emitted.emText,
              lwTold = emitted.emTold,
              lwKept = Kept {
                keptRows =
                  filter
                    ((row : LinkedBinding) => omHasKey row.lbName hidden)
                    (planBindings described),
                keptFacts = emitted.emKept,
              },
              lwRows = UnitRows {
                urBindings =
                  filter
                    ((row : LinkedBinding) => not (omHasKey row.lbName hidden))
                    (planBindings described),
                urInstances =
                  linkedInstancesOf described.instances described.methods,
                urUnfoldings = handed.sitedUnfoldings,
                urBinds = handed.sitedBinds,
                urEntries = handed.sitedEntries,
                urBinders =
                  filterMap
                    (binderRowIn state.stFacts.pfBinders)
                    (bodyBinderIds exposedBinds exposedEntries),
              },
              lwFunctions = functions,
              lwEntries = entries,
              lwNames =
                namesRead
                  linked.linkedUnfoldings
                  [initial, optimised, lowered]
                  readBinds
                  readEntries
                  binders,
              lwSymbols = emitted.emDeclared,
              lwBinders = binders,
              lwTypes =
                typesNamed [initial, optimised, lowered] readBinds readEntries
                  ++ emitted.emRosters,
            }

-- The Core names of other modules, and the names of copies a pass made, that
-- the lowering of a unit could have read a row or an emitter fact of.  Every reader of those asks by a name its
-- program holds, so they are the names the unit's program held before the
-- passes, after the optimising ones and at the end ([programs]), those in the
-- bodies of other units it read ([binds], [entries]), the binders the renaming
-- pass asked about ([binders]), and the head of each unfolding, of those the
-- unit sees ([unfoldings]), whose target is among the names so found: a call
-- of the target becomes a call of the head.
namesRead : List LinkedUnfolding ->
  List CProgram ->
  List CBind ->
  List CImplEntry ->
  List String ->
  List String
namesRead unfoldings programs binds entries binders =
  let seen : HashMap String Unit = new ()
  let note =
    (_ : Unit) e => match e
      CVar name _ => insertInPlace name () seen
      CMethod name _ => insertInPlace name () seen
      CDict name _ => insertInPlace name () seen
      _ => ()
  let ofBind =
    (CBind _ clauses _ _) =>
      each ((CClause _ body) => foldExpr note () body) clauses
  let ofEntry =
    entry =>
      let (_, body) = entryParts entry
      foldExpr note () body
  each
    ((CProgram own _ _ impls _ _) =>
      each ofBind own
      each ofEntry impls)
    programs
  each ofBind binds
  each ofEntry entries
  each (name => insertInPlace name () seen) binders
  forwarded unfoldings seen
  sort (filter (name => isOwnedName name || isCopyName name) (hashKeys seen))

-- [seen] with the head of every unfolding of [unfoldings] whose target it
-- holds: a top-level binding's name, an impl entry's method.
forwarded : List LinkedUnfolding -> HashMap String Unit -> Unit
forwarded unfoldings seen = go ()
  where
    go () =
      let added =
        fold
          (count (row : LinkedUnfolding) =>
            let target = match row.luTarget
              TopLevel name => name
              ImplEntry method _ => method
            if isSome (get target seen) then
              fold
                (inner head =>
                  if isSome (get head seen) then
                    inner
                  else
                    insertInPlace head () seen
                    inner + 1)
                count
                (tableHeadNames (Some row.luUnfolding))
            else
              count)
          0
          unfoldings
      if added > 0 then go ()

-- The names the lowering [made] of the unit [mid] read (`functionRead` and the
-- reads beside it).  A signature is read by the name a module declares, and
-- the unit's check reads the signature of every name its source writes
-- (`writtenIn`) and of the names its program holds, which lowering may write
-- where the source does not.  The constructors of a type are read by each
-- constructor's and each field's name: under `typeRead` of those its source
-- writes (`typesWritten`), which its check resolved, and under `heldRead` of
-- those its programs hold (`Lowering.lwTypes`), which it was lowered
-- against.  Beside
-- them are the reads [mentioned] of the bodies its interface digest holds
-- (`restDigest`).
readsOf : UnitRun -> String -> Lowering -> List String -> List String
readsOf run mid made mentioned =
  let tokens = writtenIn run mid
  let written =
    filter
      (name => not (capital name))
      (map ((token : Tok) => token.tkText) tokens)
  map functionRead made.lwFunctions
    ++ map entryRead made.lwEntries
    ++ map rowRead made.lwNames
    ++ map symbolRead made.lwSymbols
    ++ omKeys
      (omFromNames
        (map signatureRead (written ++ map bareName made.lwNames)
          ++ map typeRead (typesRead tokens)
          ++ map heldRead made.lwTypes
          ++ mentioned)
        omEmpty)
    ++ map headRead made.lwBinders
    ++ map keptRead (optionOr [] (omLookup mid run.runPrivy))

-- The identifiers the source of module [mid] writes; none where the run has
-- no store, and so no source.
writtenIn : UnitRun -> String -> List Tok
writtenIn run mid = match run.runStore
  Some store => match omLookup mid store.storePaths
    Some path => match loadedSourceOf path
      Some text => identifierTokens text
      None => []
    None => []
  None => []

-- The names a unit whose source is [tokens] reads the constructors of a type
-- under, for its check.  A name is told as `bareName` gives it, so a written
-- name is read under that too.
typesRead : List Tok -> List String
typesRead tokens = flatMap (name => [name, bareName name]) (typesWritten tokens)

-- The names among [tokens] that a source can write a constructor or a field
-- by: a constructor starts with a capital, and a field is written after a `.`
-- or inside braces, in a record, an update or a pattern.
typesWritten : List Tok -> List String
typesWritten tokens =
  filterMap
    ((token : Tok) =>
      if capital token.tkText || token.tkAfterDot || token.tkInBrace then
        Some token.tkText
      else
        None)
    tokens

-- Whether [name] starts with a capital, as a constructor's does.
capital : String -> Bool
capital name =
  let first = stringSlice 0 1 name
  first >= "A" && first <= "Z"

-- [visible] with, of the type declarations of every module but [mid] and
-- `core`, those a constructor or a field of which is among [named].
namedTypes : String ->
  OrdMap Unit ->
  List (String, List Decl) ->
  List (String, List Decl)
namedTypes mid named visible =
  map
    ((other, decls) =>
      if other == mid || other == "core" then
        (other, decls)
      else
        (
          other,
          filter
            (decl => match typeAloneNames decl
              Some names => any (name => omHasKey name named) names
              None => True)
            decls,
        ))
    visible

-- [out], which the unit of module [owner] hands on, with only what a unit
-- that read the names [names], declared the symbols [symbols] and asked about
-- the binders [binders] read of what it tells by name.
readAlone : OrdMap Unit ->
  OrdMap Unit ->
  OrdMap Unit ->
  (String, UnitOut) ->
  UnitOut
readAlone names symbols binders (owner, out) =
  let owned = toldByName owner
  let read = name => not (owned name) || omHasKey name names
  let rows = out.outRows
  UnitOut {
    outRows = { rows |
      urBindings =
        filter ((row : LinkedBinding) => read row.lbName) rows.urBindings,
      urUnfoldings =
        filter
          ((row : LinkedUnfolding) =>
            any
                (head => omHasKey head binders)
                (tableHeadNames (Some row.luUnfolding))
              || (match row.luTarget
                TopLevel name => read name
                ImplEntry _ _ => True))
          rows.urUnfoldings,
    },
    outFacts = unitFactsAmong owned names symbols out.outFacts,
  }

-- Under `MEDAKA_UNIT_READ_CHECK=1`, whether the unit [mid] lowers to what
-- [made] holds against only what it read by name: the rows and facts no read
-- of [made] names are taken from what the units it sees hand on, the type
-- declarations none of whose constructors and fields it reads are taken from
-- the modules it sees (`namedTypes`), and the unit is lowered again.  A unit
-- that comes out otherwise read something its key does not hold.
readCheck : UnitRun ->
  String ->
  List Decl ->
  List (String, List Decl) ->
  UnitState ->
  List (String, UnitOut) ->
  Lowering ->
  <IO> Result String Unit
readCheck run mid decls visible state imported made =
  if getEnv "MEDAKA_UNIT_READ_CHECK" /= Some "1" then
    Ok ()
  else
    let alone =
      map
        (readAlone
          (omFromNames made.lwNames omEmpty)
          (omFromNames made.lwSymbols omEmpty)
          (omFromNames made.lwBinders omEmpty))
        imported
    let named = omFromNames made.lwTypes omEmpty
    match lowering run mid decls (namedTypes mid named visible) state alone
      Err _ => Err "it does not lower against what it read by name alone"
      Ok again =>
        if again.lwText /= made.lwText then
          Err "its IR is another against what it read by name alone"
        else if encodeUnitRows (canonical again.lwRows)
          /= encodeUnitRows (canonical made.lwRows) then
          Err "its rows are others against what it read by name alone"
        else if encodeUnitFacts again.lwTold /= encodeUnitFacts made.lwTold then
          Err "its facts are others against what it read by name alone"
        else
          Ok ()

-- The constructor and record names [programs], [binds] and [entries] hold,
-- in expressions and in patterns, and the field names of a record no node
-- names, each as a module declares it: what a
-- unit is lowered against of the type declarations it sees.  A variable is a
-- constructor when its name starts with a capital.
typesNamed : List CProgram -> List CBind -> List CImplEntry -> List String
typesNamed programs binds entries =
  let seen : HashMap String Unit = new ()
  let name = (n : String) => if n /= "" then insertInPlace n () seen
  -- a record's fields are read with the record, under its name where the
  -- node has one
  let record =
    (n : String) fields => if n == "" then each name fields else name n
  let ofPat = patNamed name
  let ofGuard =
    g => match g
      CGBind p _ => ofPat p
      CGBool _ => ()
  let ofArm =
    arm => match arm
      CArm p guards _ =>
        ofPat p
        each ofGuard guards
      CArmAlt p guards _ =>
        ofPat p
        each ofGuard guards
  let labels = fields => map ((CField f _ _) => f) fields
  let note =
    (_ : Unit) e => match e
      CVar n _ => if capital (bareName n) then name n
      CRecord n fields => record n (labels fields)
      CFieldAccess _ f n _ => record n [f]
      CRecordUpdate n _ fields => record n (labels fields)
      CVariantUpdate n _ fields => record n (labels fields)
      CLam pats _ => each ofPat pats
      CLet _ p _ _ => ofPat p
      CMatch _ arms => each ofArm arms
      CDecision _ arms _ => each ofArm arms
      CLetGroup group _ =>
        each
          ((CBind _ clauses _ _) =>
            each ((CClause pats _) => each ofPat pats) clauses)
          group
      CBlock stmts =>
        each
          (stmt => match stmt
            CSLet _ p _ => ofPat p
            _ => ())
          stmts
      _ => ()
  let ofBind =
    (CBind _ clauses _ _) =>
      each
        ((CClause pats body) =>
          each ofPat pats
          foldExpr note () body)
        clauses
  let ofEntry =
    entry =>
      let (pats, body) = entryParts entry
      each ofPat pats
      foldExpr note () body
  each
    ((CProgram own _ _ impls _ _) =>
      each ofBind own
      each ofEntry impls)
    programs
  each ofBind binds
  each ofEntry entries
  hashKeys seen

-- Give [name] each constructor and record name the pattern holds, and the
-- field names of a record pattern that names no record.
patNamed : (String -> Unit) -> Pat -> Unit
patNamed name (PCon c _ ps) =
  name c
  each (patNamed name) ps
patNamed name (PCons a b) =
  patNamed name a
  patNamed name b
patNamed name (PTuple ps | PList ps | POr ps) = each (patNamed name) ps
patNamed name (PAs _ _ _ p) = patNamed name p
patNamed name (PRec n _ fields _) =
  name n
  each
    ((RecPatField f _ _ sub) =>
      if n == "" then name f
      match sub
        Some p => patNamed name p
        None => ())
    fields
patNamed name (PAnn p _ | PLoc _ p) = patNamed name p
patNamed _ (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = ()

-- Lower and emit the unit [mid], which sees [visible], and go on with [next]
-- from the state that holds what it hands on.  [number] names the file of a
-- unit the store does not hold; none when another process looks for the unit
-- in the store, and a store that does not take it then ends the emission.
-- lint-disable-next-line rule-threaded-invariant
lowerOne : UnitRun ->
  Option Int ->
  (String, List Decl) ->
  List (String, List Decl) ->
  Option String ->
  (UnitState -> <IO> Unit) ->
  UnitState ->
  <IO> Unit
lowerOne run number (mid, decls) visible weak next state =
  let privy = optionOr [] (omLookup mid run.runPrivy)
  let imported =
    flatMap
      ((other, _) => match (
        omLookup other state.stOuts,
        if any (== other) privy then omLookup other state.stKept else None,
      )
        (Some out, Some kept) if other /= mid => [(other, withKept kept out)]
        (Some out, None) if other /= mid => [(other, out)]
        _ => [])
      visible
  match lowering run mid decls visible state (map snd imported)
    Err refused => refused ()
    Ok made => match readCheck run mid decls visible state imported made
      Err why => refuse "unit \{mid}: \{why}"
      Ok _ =>
        let isEntry = mid == run.runEntry
        let rows = made.lwRows
        let told = made.lwTold
        let (signed, observed, mentioned, headless) = toldDecls run mid decls
        let reads = readsOf run mid made mentioned
        let answer = answerTo run state mid
        let key = match weak
          Some w if knowsBodies run state mid => Some (strongKey w reads answer)
          _ => None
        let isStored = isSome key || isRoundTrip ()
        let rowsText = if isStored then encodeUnitRows (canonical rows) else ""
        let factsText = if isStored then encodeUnitFacts told else ""
        let kept = if isSome key then keptText made.lwKept else ""
        let owned = toldByName mid
        let handed = Handed {
          handedDigest =
            restDigest
              run
              mid
              decls
              (if isStored then
                encodeUnitRows (canonical (restRows owned rows))
              else
                "")
              (if isStored then
                encodeUnitFacts (restOfUnitFacts owned told)
              else
                "")
              observed
              (map (read => "\{read}=\{answer read}") mentioned)
              headless,
          handedBodies =
            if isSome key then
              bodyDigests rows
                ++ namedItems owned rows told
                ++ headItems mid rows
                ++ signed
                ++ (if mid == "core" then
                  []
                else
                  [(keptRead mid, keptDigest mid decls kept)])
            else
              [],
        }
        let files =
          if isEntry then
            putStr made.lwText
            Ok ([], False)
          else
            written run mid number key weak [
              made.lwText,
              rowsText,
              factsText,
              handedText handed,
              joinNl reads,
              kept,
            ]
        match files
          Err why => refuse "unit \{mid}: \{why}"
          Ok (file, isKept) => match handedOn rows told rowsText factsText
            Err why => refuse "unit \{mid}: \{why}"
            Ok out =>
              let after = withOut mid out state
              let held = match key
                Some k if isKept => withStored mid k handed after
                _ => after
              next { held |
                stKept =
                  if omHasKey mid run.runSubjects then
                    omInsert mid made.lwKept held.stKept
                  else
                    held.stKept,
                stFiles = file ++ held.stFiles,
                stEntry = if isEntry then made.lwText else held.stEntry,
                stEntryReads = if isEntry then reads else held.stEntryReads,
              }

-- Write a lowered unit that is not the entry's: a keyed unit's [texts], which
-- are its IR, its rows, its emitter facts, what it tells the units that see it,
-- the names its lowering read and what it keeps, to the store, and its key first among
-- those under its weak key; any other's IR beside the manifest, where that of
-- a keyed unit goes too when the store does not take it, on a full disk or one
-- that may not be written: the store only saves time.  Answers the IR file the
-- manifest lists and whether the store holds the unit.  The list of keys is moved
-- into place last, so a process that reads a key from it finds the unit.
written : UnitRun ->
  String ->
  Option Int ->
  Option String ->
  Option String ->
  List String ->
  <IO> Result String (List String, Bool)
written run mid number key weak texts = match (run.runStore, key, weak, texts)
  (Some store, Some k, Some w, [text, rowsText, factsText, handedText, readsText, kept]) =>
    let (ll, rowsPath, factsPath, ifacePath) = storedFiles store k
    let earlier = match readFile (candidatesPath store w)
      Ok listed => filter (/= k) (fileLines listed)
      Err _ => []
    let kept = writeAllAtomically [
      (ll, text),
      (irDigestPath store k, sha256Hex text ++ "\n"),
      (rowsPath, sealed rowsText),
      (factsPath, sealed factsText),
      (ifacePath, sealed handedText),
      (readsPath store k, sealed readsText),
      (keptPath store k, sealed kept),
      (
        candidatesPath store w,
        joinNl (k :: take (candidateLimit - 1) earlier) ++ "\n",
      ),
    ]
    match (kept, number)
      (Ok _, _) => Ok ([ll], True)
      (Err why, None) => Err why
      (Err why, Some n) =>
        ePutStrLn "units: the store does not take \{mid}: \{why}"
        besideManifest run n text
  (_, _, _, text :: _) => besideManifest run (optionOr 0 number) text
  _ => Err "not written: no text"

besideManifest : UnitRun ->
  Int ->
  String ->
  <IO> Result String (List String, Bool)
besideManifest run n text =
  let file = "\{run.runDir}/u\{debug n}.ll"
  match writeFile file text
    Ok _ => Ok ([file], False)
    Err reason => Err "not written: \{debug reason}"

-- Whether every lowered unit goes through its stored form
-- (`MEDAKA_UNIT_ROUNDTRIP=1`), so that a run with no store hands on what a
-- later run would read back.
isRoundTrip : Unit -> <IO> Bool
isRoundTrip () = getEnv "MEDAKA_UNIT_ROUNDTRIP" == Some "1"

-- What a lowered unit hands on: what a later process would read back of it,
-- every binder under an id of its own.  A body that another unit inlined
-- carries its binders' ids into that unit's bodies, and a unit that sees both
-- would otherwise meet one id where a process that read the two back meets
-- two, and number its own stored binders differently (`canonical`).  A round
-- trip (`isRoundTrip`) decodes [rowsText] and [factsText] for it as well.
handedOn : UnitRows ->
  UnitFacts ->
  String ->
  String ->
  <IO> Result String UnitOut
handedOn rows told rowsText factsText =
  if isRoundTrip () then match (
    decodeUnitRows rowsText,
    decodeUnitFacts factsText,
  )
    (Ok back, Ok facts) =>
      Ok UnitOut { outRows = freshened back, outFacts = facts }
    (Err why, _) => Err "rows do not read back: \{why}"
    (_, Err why) => Err "facts do not read back: \{why}"
  else
    Ok UnitOut { outRows = freshened rows, outFacts = told }

-- The types and files [plan] numbers that the program-wide identity of [run]
-- does not: another unit would give such a name another id.
strangers : UnitRun -> EmitPlan -> List String
strangers run plan = match plan.identity
  Err _ => []
  Ok planned =>
    let found : IdentityPlan = planned
    let known = run.runIdentity
    if omSize found.types == omSize known.types
      && omSize found.files == omSize known.files then
      []
    else
      filter (name => not (omHasKey name known.types)) (omKeys found.types)
        ++ filter (name => not (omHasKey name known.files)) (omKeys found.files)

-- ── the program record, and the emission of a part ───────────────────────────
--
-- A finished emission leaves a record in the store: every unit's source
-- digest, key and interface digest, the digest of each thing besides those
-- that its key and its closure are computed from (its imports, the ids of its
-- types and its file), the names the program-wide identity was planned over,
-- and the entry's IR.
--
-- A later run of the same modules, of which a few have another source, need
-- not see the program to know what it would emit.  When each of those few
-- still declares what it did but for the signatures and the constructors
-- that stand alone (its surface, below), the run lowers them against the
-- record (`emitPart`), each
-- from a front end run over that module's import closure alone.  When each of
-- them imports what it did, declares the types it did, has the interface
-- digest it had and tells nothing otherwise under a name another unit read,
-- every other unit's key is the one recorded, because nothing a key holds has
-- moved; and the entry's IR is the one recorded, because the entry is lowered
-- from its own source and from what the units hand on.
--
-- A unit that did read such a name (`readersOf`) has another key, which only
-- lowering it gives.  The attempt leaves the names of those units and ends,
-- and the run makes it again with them in the part (`attemptPart`): each is
-- lowered from its recorded source under the same conditions, and may in turn
-- tell something otherwise that a further unit read.  The part grows that way
-- up to `partWidest` units over `partRounds` attempts.  When a unit of the
-- part does not meet the conditions, when the entry read what moved, or when
-- the part would grow past that, the run emits the program as a run with no
-- record does, finding the units the attempts lowered in the store.
--
-- No module but those of the part is checked on that path.  A module is
-- checked against a function of another by a name it writes, and against the
-- constructors of a type by a constructor or a field it writes, and a unit
-- reads each under every such name of its source (`readsOf`), so a module no
-- read of which moved checks as it did.

-- One unit of a program record.
data UnitRecord = UnitRecord {
  recMid : String,
  recSource : String,
  recKey : String,
  recIface : String,
  -- The digest of the modules the module's source imports (`importsDigest`).
  recImports : String,
  -- The digest of the modules the unit sees (`seesDigest`).
  recSees : String,
  -- The digest of the module's surface (`surfaceDigest`); empty for the
  -- prelude's unit, which the loader does not hand over.
  recSurface : String,
}

-- A program record: the type names and the files the identity was planned
-- over, every unit but the entry in the program's order, and the entry's
-- module, source digest, the digest of its IR and the names its lowering
-- read.
data ProgramRecord = ProgramRecord {
  prTypes : List String,
  prFiles : List (String, String),
  prUnits : List UnitRecord,
  prEntry : String,
  prEntrySource : String,
  prEntryIr : String,
  prEntryReads : List String,
}

recordMagic : String
recordMagic = "mdk-prog-7"

-- The record file and the entry's IR file of the program whose units are
-- [mids], in order, under the configuration [keyConfig], whose entry the
-- emitter was handed as [srcName] and whose modules' trap sites carry [files].
-- One program has one record: the latest emission's.
recordFiles : UnitStore ->
  KeyConfig ->
  String ->
  List (String, String) ->
  List String ->
  (String, String)
recordFiles store keyConfig srcName files mids =
  let id =
    sha256Hex
      (joinNl
        ([recordMagic, store.storeCompiler, keyConfig.kcProgram, srcName]
          ++ map ((mid, file) => "\{mid}=\{file}") files
          ++ mids))
  ("\{store.storeDir}/prog-\{id}.rec", "\{store.storeDir}/prog-\{id}.ll")

-- The file that names the modules, in order, of the last emission of the
-- entry [srcName] under [keyConfig], whatever they were: what a run whose
-- modules have no record says of them is read from it.
lastPath : UnitStore -> KeyConfig -> String -> String
lastPath store keyConfig srcName =
  let id =
    sha256Hex
      (joinNl [recordMagic, store.storeCompiler, keyConfig.kcProgram, srcName])
  "\{store.storeDir}/prog-last-\{id}.mids"

-- A record is filed under the path of its entry, so the first emission of a
-- tree finds none and emits the whole program, though its sources may be,
-- but for an edit, those another tree emitted.  So every emission that leaves
-- a record also leaves it, with the entry's IR, in its unit directory, under
-- a name that says the compiler, the configuration and the modules and holds
-- no path.  A build keeps the pair with the binary it made, and hands the pair
-- of the binary a tree was given to that tree's emissions
-- (`MEDAKA_UNIT_BASE`, a directory), which plan against it when the store
-- holds no record of their own.

-- The record file and the entry's IR file of such a pair in [dir].
baseFiles : String ->
  UnitStore ->
  KeyConfig ->
  List (String, String) ->
  List String ->
  (String, String)
baseFiles dir store keyConfig files mids =
  let id =
    sha256Hex
      (joinNl
        ([recordMagic, "base", store.storeCompiler, keyConfig.kcProgram]
          ++ map ((mid, file) => "\{mid}=\{file}") files
          ++ mids))
  ("\{dir}/base-\{id}.rec", "\{dir}/base-\{id}.ll")

-- The modules of [record], in order, entry last.
recordMids : ProgramRecord -> List String
recordMids record =
  map (u => (u : UnitRecord).recMid) record.prUnits ++ [record.prEntry]

-- Leave [record] and the entry's IR [entryIr] in the unit directory [dir] for
-- another tree.  It is a shortcut, as the record is: nothing here fails the
-- emission.
writeBase : String ->
  UnitStore ->
  KeyConfig ->
  ProgramRecord ->
  String ->
  <IO> Unit
writeBase dir store keyConfig record entryIr = match encodeRecord record
  None => ()
  Some body =>
    let (recPath, llPath) =
      baseFiles dir store keyConfig record.prFiles (recordMids record)
    attempted (writeAllAtomically [(llPath, entryIr), (recPath, sealed body)])

-- The record and entry IR at [paths], when both read and the record is of the
-- trap-site [files].
recordAt : (String, String) ->
  List (String, String) ->
  <IO> Option (ProgramRecord, String)
recordAt (recPath, llPath) files = match (
  andThen (readSealed recPath) decodeRecord,
  readFile llPath,
)
  (Some record, Ok entryText) if record.prFiles == files =>
    Some (record, entryText)
  _ => None

-- The pair the tree was handed for the modules [mids], when it holds one whose
-- entry IR is the text the record says: the two files were copied one by one.
baseRecord : UnitStore ->
  KeyConfig ->
  List (String, String) ->
  List String ->
  <IO> Option (ProgramRecord, String)
baseRecord store keyConfig files mids =
  let dir = optionOr "" (getEnv "MEDAKA_UNIT_BASE")
  let handed =
    if dir == "" then
      None
    else
      recordAt (baseFiles dir store keyConfig files mids) files
  match handed
    Some (record, entryText) if wholePair mids record entryText =>
      ePutStrLn
        "units: this tree has no record of an emission, and plans from the one handed to it"
      handed
    _ => None

-- The record the tree was handed (`MEDAKA_UNIT_BASE`), whatever its modules
-- are, when this compiler left it for units keyed as [keyConfig] keys them and
-- an entry with no profile, as a tree's build emits its own: its name says
-- so.  A program with no record of its own is forecast from it
-- (`bodiesWanted`): the scratch program of a `medaka test` run is mostly the
-- modules of the program the tree's build emitted, and so is another program
-- of the tree's project.  Only the units of the record are read, which a
-- profile is no part of.
handedRecord : UnitStore -> KeyConfig -> <IO> Option ProgramRecord
handedRecord store keyConfig =
  let dir = optionOr "" (getEnv "MEDAKA_UNIT_BASE")
  let named name = do
    record <- andThen (readSealed "\{dir}/\{name}") decodeRecord
    let (recPath, _) =
      baseFiles
        dir
        store
        (unconfined keyConfig)
        record.prFiles
        (recordMids record)
    if recPath == "\{dir}/\{name}" then Some record else None
  if dir == "" then
    None
  else
    findMap
      named
      (filter (endsWith ".rec") (optionOr [] (toOption (listDir dir))))

-- Whether [record] is of the modules [mids] and [entryText] the IR it names.
wholePair : List String -> ProgramRecord -> String -> Bool
wholePair mids record entryText =
  recordMids record == mids && sha256Hex entryText == record.prEntryIr

-- The digest of what another module reads of the declarations [decls] of
-- [mid] as the loader parsed them, without the signatures and the
-- constructors that stand alone (`frontend.observed_decls.observedParts`):
-- every declaration but the body of a function that has a signature, and but
-- what a reader is keyed on by its name.  [brought] is over the modules as
-- parsed too (`broughtNames`).  A module whose surface changed hands on something else in
-- its interface digest, so a run that finds one emits the whole program
-- without first trying a part.
surfaceDigest : OrdMap (List String) ->
  OrdMap Unit ->
  String ->
  List Decl ->
  String
surfaceDigest brought among mid decls =
  let parts : ObservedParts = observedParts brought among mid decls
  sha256Hex parts.opRest

-- The digest of the modules [decls] imports.
importsDigest : List Decl -> String
importsDigest decls = sha256Hex (joinNl (useModuleIds decls))

-- The digest of the modules [mid] sees among [closures] (`importClosures`).
seesDigest : OrdMap (OrdMap Unit) -> String -> String
seesDigest closures mid =
  sha256Hex (joinNl (omKeys (optionOr omEmpty (omLookup mid closures))))

-- A record as text, a row a line and a tab between fields; none when a field
-- holds a tab or a line break.
encodeRecord : ProgramRecord -> Option String
encodeRecord record =
  let rows =
    [[recordMagic]]
      ++ [["E", record.prEntry, record.prEntrySource, record.prEntryIr]]
      ++ map (name => ["T", name]) record.prTypes
      ++ map (name => ["R", name]) record.prEntryReads
      ++ map ((mid, file) => ["F", mid, file]) record.prFiles
      ++ map
        (u => [
          "U",
          u.recMid,
          u.recSource,
          u.recKey,
          u.recIface,
          u.recImports,
          u.recSees,
          u.recSurface,
        ])
        record.prUnits
  if all (all plainField) rows then
    Some (joinNl (map (join "\t") rows) ++ "\n")
  else
    None

plainField : String -> Bool
plainField field = not (contains "\t" field) && not (contains "\n" field)

decodeRecord : String -> Option ProgramRecord
decodeRecord text = match map (split "\t") (filter (/= "") (lines text))
  [magic] :: ["E", entry, source, ir] :: rest if magic == recordMagic =>
    let types =
      flatMap
        (row => match row
          ["T", name] => [name]
          _ => [])
        rest
    let files =
      flatMap
        (row => match row
          ["F", mid, file] => [(mid, file)]
          _ => [])
        rest
    let reads =
      flatMap
        (row => match row
          ["R", name] => [name]
          _ => [])
        rest
    let units =
      flatMap
        (row => match row
          ["U", mid, src, key, iface, imports, sees, surface] => [
            UnitRecord {
              recMid = mid,
              recSource = src,
              recKey = key,
              recIface = iface,
              recImports = imports,
              recSees = sees,
              recSurface = surface,
            },
          ]
          _ => [])
        rest
    if length types + length files + length reads + length units
      == length rest then
      Some ProgramRecord {
        prTypes = types,
        prFiles = files,
        prUnits = units,
        prEntry = entry,
        prEntrySource = source,
        prEntryIr = ir,
        prEntryReads = reads,
      }
    else
      None
  _ => None

-- Leave the record of the emission [state] ends, when the store holds every
-- unit but the entry's.  The record is a shortcut for a later run and its
-- absence costs that run its time, so nothing here fails the emission.
saveRecord : UnitRun -> UnitState -> <IO> Unit
saveRecord run state = match run.runStore
  None => ()
  Some store =>
    let others = filter ((mid, _) => mid /= run.runEntry) run.runUnits
    let (recPath, _) =
      recordFiles
        store
        run.runKeyConfig
        run.runSource
        run.runFileList
        (map fst run.runUnits)
    let last = match andThen (readSealed recPath) decodeRecord
      Some earlier => earlier.prUnits
      None => []
    -- The surface of a module whose source is the one last recorded is the
    -- one recorded with it.  A program with no record of its own, one whose
    -- modules are not those of the last emission, reads the record of that
    -- emission, whose modules are all but a few of this one's.
    let known =
      fold
        (acc (u : UnitRecord) =>
          omInsert "\{u.recMid}=\{u.recSource}" u.recSurface acc)
        omEmpty
        (lastSurfaces store run ++ last)
    let parsed =
      fold (acc (mid, decls) => omInsert mid decls acc) omEmpty run.runParsed
    let sees = importClosures run.runEntry run.runParsed
    let rows = filterMap (unitRecordOf run store state known parsed sees) others
    match movedSince last rows
      Some said => ePutStrLn said
      None => ()
    match omLookup run.runEntry store.storeSources
      Some source if state.stEntry /= "" && length rows == length others =>
        let record = ProgramRecord {
          prTypes = run.runTypeNames,
          prFiles = run.runFileList,
          prUnits = rows,
          prEntry = run.runEntry,
          prEntrySource = source,
          prEntryIr = sha256Hex state.stEntry,
          prEntryReads = state.stEntryReads,
        }
        writeRecord
          store
          run.runKeyConfig
          run.runSource
          record
          (Some state.stEntry)
        writeBase run.runDir store run.runKeyConfig record state.stEntry
      _ => ()

-- What an emission of the whole program says of its units [rows] against
-- those the last emission of the same modules recorded ([last]): how many have
-- another key, and which modules have another source or hand on another
-- interface digest.  A unit with another key was lowered again unless the
-- store held it, so this names what an emission's lowering was owed to.
-- Nothing when every key stands or nothing was recorded.
movedSince : List UnitRecord -> List UnitRecord -> Option String
movedSince last rows =
  let before =
    fold (acc (u : UnitRecord) => omInsert u.recMid u acc) omEmpty last
  let differing =
    pick =>
      filterMap
        ((u : UnitRecord) => match omLookup u.recMid before
          Some was if pick was /= pick u => Some u.recMid
          _ => None)
        rows
  let keys = differing ((u : UnitRecord) => u.recKey)
  if isEmpty keys then
    None
  else
    Some
      "units: \{debug (length keys)} of \{debug (length rows)} have another key than at the last emission; another source: \{someOf (differing ((u : UnitRecord) => u.recSource))}; another interface digest: \{someOf (differing ((u : UnitRecord) => u.recIface))}"

-- The first few of [names], and how many more there are.
someOf : List String -> String
someOf names =
  if isEmpty names then
    "none"
  else if length names <= 8 then
    join ", " names
  else
    "\{join ", " (take 8 names)} and \{debug (length names - 8)} more"

unitRecordOf : UnitRun ->
  UnitStore ->
  UnitState ->
  OrdMap String ->
  OrdMap (List Decl) ->
  OrdMap (OrdMap Unit) ->
  (String, List Decl) ->
  Option UnitRecord
unitRecordOf run store state known parsed sees (mid, decls) = match (
  omLookup mid store.storeSources,
  omLookup mid state.stStored,
  omLookup mid state.stIfaces,
)
  (Some source, Some key, Some iface) => Some
    UnitRecord {
      recMid = mid,
      recSource = source,
      recKey = key,
      recIface = iface,
      recImports = importsDigest (optionOr decls (omLookup mid parsed)),
      recSees = seesDigest sees mid,
      -- A module handed on as its heads is one the record that forecast it
      -- holds under this source (`lastSurfaces`), and its heads say nothing of
      -- its surface: no surface is recorded for it otherwise, and a plan that
      -- reads the record then emits the whole program.
      recSurface = match (
        omLookup "\{mid}=\{source}" known,
        omLookup mid parsed,
      )
        (Some surface, _) => surface
        (None, Some written) if not (any hasHeadBody written) =>
          surfaceDigest run.runBroughtParsed omEmpty mid written
        _ => "",
    }
  _ => None

-- Write [record], with the entry's IR when it is [entryIr] and not the file
-- already there.
writeRecord : UnitStore ->
  KeyConfig ->
  String ->
  ProgramRecord ->
  Option String ->
  <IO> Unit
writeRecord store keyConfig srcName record entryIr =
  let mids = recordMids record
  let (recPath, llPath) =
    recordFiles store keyConfig srcName record.prFiles mids
  match encodeRecord record
    None => ()
    Some body =>
      attempted
        (writeAllAtomically
          ((match entryIr
              Some text => [(llPath, text)]
              None => [])
            ++ [
              (recPath, sealed body),
              (lastPath store keyConfig srcName, joinNl mids ++ "\n"),
              (lastRecordPath store keyConfig srcName, sealed body),
              (sharedRecordPath store keyConfig record.prEntry, sealed body),
            ]))

-- A copy of the record of the last emission of the entry [srcName] under
-- [keyConfig], whatever its modules were: an emission of other modules has no
-- record of its own, and reads which units the store holds from this one
-- (`bodiesWanted`).
lastRecordPath : UnitStore -> KeyConfig -> String -> String
lastRecordPath store keyConfig srcName =
  let id =
    sha256Hex
      (joinNl [recordMagic, store.storeCompiler, keyConfig.kcProgram, srcName])
  "\{store.storeDir}/prog-last-\{id}.units"

-- `lastRecordPath` for a tree that has emitted nothing yet: the record of the
-- last emission, by any tree, of a program whose entry is the module [entry].
-- What is read from either is a forecast, or is taken for a module whose source
-- digest is the recorded one, so a record of another program costs time and
-- nothing else.
sharedRecordPath : UnitStore -> KeyConfig -> String -> String
sharedRecordPath store keyConfig entry =
  let id =
    sha256Hex
      (joinNl [
        recordMagic,
        "any tree",
        store.storeCompiler,
        keyConfig.kcProgram,
        entry,
      ])
  "\{store.storeDir}/prog-last-\{id}.units"

-- The record of the last emission of the entry [srcName], the module [entry]:
-- this tree's, or else any tree's.
lastRecordOf : UnitStore ->
  KeyConfig ->
  String ->
  String ->
  <IO> Option ProgramRecord
lastRecordOf store keyConfig srcName entry =
  match readSealed (lastRecordPath store keyConfig srcName)
    Some text => decodeRecord text
    None =>
      andThen (readSealed (sharedRecordPath store keyConfig entry)) decodeRecord

-- The units of the record an emission of [run]'s program is forecast from
-- (`forecastRecord`): the surface of each is the one a module of the same
-- source has in the program of [run].
lastSurfaces : UnitStore -> UnitRun -> <IO> List UnitRecord
lastSurfaces store run =
  match forecastRecord store run.runKeyConfig run.runSource run.runEntry
    Some earlier => earlier.prUnits
    None => []

-- The record `bodiesWanted` reads which units the store holds from: that of
-- the last emission of the entry, or else the one the tree was handed.
forecastRecord : UnitStore ->
  KeyConfig ->
  String ->
  String ->
  <IO> Option ProgramRecord
forecastRecord store keyConfig srcName entry =
  orElse
    (lastRecordOf store keyConfig srcName entry)
    (handedRecord store keyConfig)

-- ── the modules an emission holds the bodies of ─────────────────────────────
--
-- An emission of the whole program lowers the units the store does not hold,
-- and of every other module it reads the types, the interfaces and the names:
-- what the stored unit hands on stands for the rest.  So the front end is told
-- which modules it need not hold the bodies of, and seeds each of them from
-- its stored tree with the bodies replaced (`interface_files.withoutBodies`).
--
-- Which those are is read from the last record.  A module's unit is the
-- recorded one when its source is the recorded one, its trap sites name the
-- file the record names (a tree with no root to name them from names them by
-- its own path), the recorded unit is in the store, and it sees no module that
-- moved: it is then lowered from the same text against the same units.  A unit
-- sees a module it does not import, so one new module moves every unit that
-- sees it.  A module that declares an interface keeps its bodies whatever the
-- record says (`declaresInterface`).
--
-- The answer is a forecast.  A unit the run was handed without its bodies and
-- does not find in the store starts the emission again with every body
-- (`againWithBodies`), and a module the front end checks instead of serving
-- holds its bodies whatever was said of it.

-- The modules of [mods], the loader's with the entry last, that an emission
-- under [config] and the prelude texts [prelude] holds the bodies of, for the
-- entry path [srcName], their trap sites named as [files] says: none without a
-- unit store or a last record (`lastRecordOf`), when the
-- prelude moved, or when fewer than a quarter of the modules would go without.
-- `MEDAKA_UNIT_HEADS=0` turns it off.
export
bodiesWanted : PassConfig ->
  Option (String, String) ->
  String ->
  List (String, String) ->
  List (String, String, List Decl) ->
  <IO> Option (OrdMap Unit)
bodiesWanted config prelude srcName files mods =
  if getEnv "MEDAKA_EMIT_UNITS" /= Some "1"
    || getEnv headsEnv == Some "0"
    || isRoundTrip () then
    None
  else do
    store <- unitStoreOfEnv prelude mods
    let entry = match reverse mods
      (mid, _, _) :: _ => mid
      [] => ""
    let keyConfig = configOf config
    record <- forecastRecord store keyConfig srcName entry
    bodiesAgainst
      store
      record
      (omFromPairs files omEmpty)
      (map ((mid, _, decls) => (mid, decls)) mods)

-- A module that declares an interface holds bodies another unit lowers: an
-- impl that omits a method takes the interface's default, and its unit lowers
-- the default itself (`hiddenOf`).  Such a module keeps its bodies, so what the
-- drive makes of the declaration is what it makes of it in any emission.
declaresInterface : Decl -> Bool
declaresInterface (DAttrib _ inner) = declaresInterface inner
declaresInterface (DInterface { ... }) = True
-- lint-disable-next-line rule-walker-wildcard
declaresInterface _ = False

bodiesAgainst : UnitStore ->
  ProgramRecord ->
  OrdMap String ->
  List (String, List Decl) ->
  <IO> Option (OrdMap Unit)
bodiesAgainst store record files units =
  let filed = omFromPairs record.prFiles omEmpty
  let recorded =
    fold
      (acc (u : UnitRecord) => omInsert u.recMid u acc)
      omEmpty
      record.prUnits
  let held mid = match omLookup mid recorded
    Some u =>
      let (ll, _, _, _) = storedFiles store u.recKey
      omLookup mid store.storeSources == Some u.recSource
        && omLookup mid files == omLookup mid filed
        && fileExists ll
    None => False
  -- The entry is no recorded unit: it is lowered by every emission.
  let moved = filter (mid => not (held mid)) (map fst units)
  let sees = importClosures "" units
  let wanted =
    fold
      (acc (mid, decls) =>
        let seen = optionOr omEmpty (omLookup mid sees)
        if any declaresInterface decls
          || any (other => other == mid || omHasKey other seen) moved then
          omInsert mid () acc
        else
          acc)
      omEmpty
      units
  if held "core" && 4 * omSize wanted <= 3 * length units then
    Some wanted
  else
    None

-- What a run can emit from the record of an earlier emission of its modules:
-- the store, the record, the entry's recorded IR, the configuration the record
-- is filed under and the units whose source is not the recorded one.
export data PartPlan = PartPlan {
  ppStore : UnitStore,
  ppRecord : ProgramRecord,
  ppEntryText : String,
  ppKeyConfig : KeyConfig,
  ppSource : String,
  ppChanged : List String,
  -- When a changed module imports other modules than recorded, each changed
  -- module with its `importsDigest` and `seesDigest` now: one that imports
  -- what it did may see other modules through one that does not.
  ppLinks : List (String, String, String),
  -- The modules each module of the program sees (`importClosures`), worked
  -- out when a unit tells something otherwise and its readers are looked for.
  ppSees : Unit -> OrdMap (OrdMap Unit),
}

-- Whether no unit of the program of [plan] changed since its record.
export
nothingChanged : PartPlan -> Bool
nothingChanged plan = isEmpty plan.ppChanged

-- The most changed units a part may hold.  Each one's front end runs over its
-- import closure, and past a few the closures together are most of the program.
partLimit : Int
partLimit = 6

-- The most units a part may hold once the units that read what a changed one
-- tells otherwise have joined it, and the most attempts a part is given to
-- find them.  A unit that joins is lowered from its recorded source, so what
-- it costs is its lowering and the front end over its import closure.
partWidest : Int
partWidest = 16

partRounds : Int
partRounds = 3

-- Where an attempt leaves the units that would have to join its part.
askedPath : String -> String
askedPath dir = "\{dir}/part.asked"

-- Where an attempt that ends without the part leaves the reason.
whyPath : String -> String
whyPath dir = "\{dir}/part.why"

-- Where an attempt's standard error goes: the warnings of the modules it
-- checked, which the run prints when the attempt emitted its part.
saidPath : String -> String
saidPath dir = "\{dir}/part.said"

-- End an attempt in [dir] that cannot emit its part, for the reason [why].
gaveUp : String -> String -> <IO> Unit
gaveUp dir why =
  attempted (writeFile (whyPath dir) why)
  stageExit 1

-- The modules of [mods] an attempt on [plan] need not hold the bodies of: it
-- lowers the changed units alone, so every other module but one that declares
-- an interface (`declaresInterface`).  None under `MEDAKA_UNIT_HEADS=0`.
export
partWithout : PartPlan -> List (String, String, List Decl) -> <IO> OrdMap Unit
partWithout plan mods =
  if getEnv headsEnv == Some "0" then
    omEmpty
  else
    let lowered = omFromNames plan.ppChanged omEmpty
    omFromNames
      (filterMap
        ((mid, _, decls) =>
          if omHasKey mid lowered || any declaresInterface decls then
            None
          else
            Some mid)
        mods)
      omEmpty

-- Where an attempt leaves the module it read as its heads and the module
-- store does not serve.
unservedPath : String -> String
unservedPath dir = "\{dir}/part.unserved"

-- End an attempt in [dir] whose drive read the module [mid] as its heads and
-- finds that the module store does not serve it: the drive would have to check
-- a module it holds no body of.  The run then starts again with every body
-- (`againUnserved`).
export
partUnserved : String -> String -> <IO> Unit
partUnserved dir mid =
  attempted (writeFile (unservedPath dir) mid)
  stageExit 1

-- Say that the program is emitted whole though a record of it is in the
-- store, and [why].
wholeSaid : String -> <IO> Unit
wholeSaid why = ePutStrLn "units: the whole program is emitted: \{why}"

-- The plan for the modules [mods] the loader handed over, entry last, under
-- [config] and the prelude texts [prelude], for the entry path [srcName] and
-- the trap-site [files] an emission of them is given: none unless the store
-- holds a record of these modules whose entry and prelude are the ones loaded,
-- the entry's IR beside it and every recorded unit whose source did not
-- change.  `MEDAKA_UNIT_PART=0` turns the shortcut off.
export
partPlanOf : PassConfig ->
  Option (String, String) ->
  String ->
  List (String, String) ->
  List (String, String, List Decl) ->
  <IO> Option PartPlan
partPlanOf config prelude srcName files mods =
  if getEnv "MEDAKA_EMIT_UNITS" /= Some "1"
    || getEnv "MEDAKA_UNIT_PART" == Some "0"
    || isRoundTrip () then
    None
  else do
    store <- unitStoreOfEnv prelude mods
    planIn store (configOf config) srcName files mods

-- `partPlanOf` over the store [store], for the configuration text [keyConfig].
planIn : UnitStore ->
  KeyConfig ->
  String ->
  List (String, String) ->
  List (String, String, List Decl) ->
  <IO> Option PartPlan
planIn store keyConfig srcName files mods =
  let mids = "core" :: map ((mid, _, _) => mid) mods
  let found =
    match recordAt (recordFiles store keyConfig srcName files mids) files
      Some own => Some own
      None => baseRecord store keyConfig files mids
  match found
    Some (record, entryText) =>
      planAgainst store keyConfig srcName mods mids record entryText
    None =>
      match readFile (lastPath store keyConfig srcName)
        Ok text => wholeSaid (otherModules (fileLines text) mids)
        Err _ => ()
      None

-- How the modules [now] differ from [last], those of the last emission of the
-- same entry, when no record is of them.
otherModules : List String -> List String -> String
otherModules last now =
  let before = omFromNames last omEmpty
  let after = omFromNames now omEmpty
  let new = filter (mid => not (omHasKey mid before)) now
  let gone = filter (mid => not (omHasKey mid after)) last
  if isEmpty new && isEmpty gone then
    if last == now then
      "the record of the last emission cannot be read, or is of other files"
    else
      "its modules are not in the order of the last emission"
  else
    "its modules are not those of the last emission; new: \{someOf new}; gone: \{someOf gone}"

planAgainst : UnitStore ->
  KeyConfig ->
  String ->
  List (String, String, List Decl) ->
  List String ->
  ProgramRecord ->
  String ->
  <IO> Option PartPlan
planAgainst store keyConfig srcName mods mids record entryText =
  let recorded = map (u => (u : UnitRecord).recMid) record.prUnits
  let changed =
    filterMap
      ((u : UnitRecord) =>
        if omLookup u.recMid store.storeSources == Some u.recSource then
          None
        else
          Some u.recMid)
      record.prUnits
  let kept =
    filter ((u : UnitRecord) => not (any (== u.recMid) changed)) record.prUnits
  let among = omFromNames mids omEmpty
  let brought = broughtNames (map ((mid, _, decls) => (mid, decls)) mods)
  let sameSurface =
    (u : UnitRecord) =>
      not (any (== u.recMid) changed)
        || any
          ((mid, _, decls) =>
            mid == u.recMid
              && surfaceDigest brought among mid decls == u.recSurface)
          mods
  let written =
    fold (acc (mid, _, decls) => omInsert mid decls acc) omEmpty mods
  let relinked =
    filter
      ((u : UnitRecord) =>
        any (== u.recMid) changed
          && map importsDigest (omLookup u.recMid written) /= Some u.recImports)
      record.prUnits
  -- A module that imports another module than it did is seen by units that
  -- may now see that module too, and each such unit's key holds the modules
  -- it sees.
  let closures =
    if isEmpty relinked then
      omEmpty
    else
      importClosures record.prEntry (map ((mid, _, decls) => (mid, decls)) mods)
  let seeingMore =
    if isEmpty relinked then
      []
    else
      filterMap
        ((u : UnitRecord) =>
          if any (== u.recMid) changed
            || seesDigest closures u.recMid == u.recSees then
            None
          else
            Some u.recMid)
        record.prUnits
  let unmet =
    if recorded ++ [record.prEntry] /= mids then
      Some "its modules are not those of the last emission"
    else if omLookup record.prEntry store.storeSources
      /= Some record.prEntrySource then
      Some "the entry \{record.prEntry} changed"
    else if any (== "core") changed then
      Some "the prelude changed"
    else if length changed > partLimit then
      Some
        "\{debug (length changed)} modules changed, and a part starts from at most \{debug partLimit}"
    else if not (all sameSurface record.prUnits) then
      Some
        "\{someOf (map (u => (u : UnitRecord).recMid) (filter (u => not (sameSurface u)) record.prUnits))} changed in more than function bodies, signatures and constructors"
    else if not (isEmpty seeingMore) then
      Some
        "\{someOf (map (u => (u : UnitRecord).recMid) relinked)} imports other modules, and \{someOf seeingMore} see other modules for it"
    else if sha256Hex entryText /= record.prEntryIr
      || not
        (all
          ((u : UnitRecord) =>
            let (ll, _, _, _) = storedFiles store u.recKey
            fileExists ll)
          kept) then
      Some "the store no longer holds every unit of the last emission"
    else
      None
  match unmet
    Some why =>
      wholeSaid why
      None
    None => Some PartPlan {
      ppStore = store,
      ppRecord = record,
      ppEntryText = entryText,
      ppKeyConfig = keyConfig,
      ppSource = srcName,
      ppChanged = changed,
      ppLinks =
        if isEmpty relinked then
          []
        else
          filterMap
            ((u : UnitRecord) =>
              if any (== u.recMid) changed then
                Some (
                  u.recMid,
                  importsDigest (optionOr [] (omLookup u.recMid written)),
                  seesDigest closures u.recMid,
                )
              else
                None)
            record.prUnits,
      ppSees =
        _ =>
          importClosures
            record.prEntry
            (map ((mid, _, decls) => (mid, decls)) mods),
    }

-- The text of an entry whose import closure is that of the units of [plan]
-- that changed, and which does nothing: the program `emitPart` is handed is
-- loaded from it.
export
partEntryText : PartPlan -> String
partEntryText plan =
  joinNl
      (map
        ((n, mid) => "import \{mid} as Part\{debug n}")
        (zip (range 0 (length plan.ppChanged)) plan.ppChanged))
    ++ "\n\nmain = ()\n"

-- Emit the program of [plan], none of whose units changed, into [dir]: the
-- recorded units' files in the manifest, and the recorded IR of the entry on
-- stdout.
export
emitRecorded : String -> PartPlan -> <IO> Unit
emitRecorded dir plan = match writePartManifest dir plan omEmpty
  Err why => refuse "units: no manifest written: \{why}"
  Ok _ =>
    ePutStrLn "units: no module changed since the last emission"
    -- The binary this build links may be the first of its name in the build
    -- cache (a new commit, a new day), and takes the pair with it.
    writeBase dir plan.ppStore plan.ppKeyConfig plan.ppRecord plan.ppEntryText
    putStr plan.ppEntryText

-- The manifest of [plan] with the units of [keys] under their new keys.
writePartManifest : String ->
  PartPlan ->
  OrdMap String ->
  <IO> Result String Unit
writePartManifest dir plan keys =
  let listed =
    map
      ((u : UnitRecord) =>
        let (ll, _, _, _) =
          storedFiles plan.ppStore (optionOr u.recKey (omLookup u.recMid keys))
        ll)
      plan.ppRecord.prUnits
  match writeFile "\{dir}/manifest" (joinNl listed ++ "\n")
    Err reason => Err (debug reason)
    Ok _ => Ok ()

-- The module a type's dispatch word names (`types.route_key.typeTagOf`), and
-- none for a word of the prelude.
typeModule : String -> String
typeModule word = match stringLastIndexOf "." word
  Some i => stringSlice 0 i word
  None => ""

-- Lower the changed units of [plan] from [units], the elaborated program
-- loaded from `partEntryText`, its made-up entry last, and leave the manifest
-- and the new record in place when each of them imports what it did, declares
-- the types it did and hands on what it did.  [sources] is the source digest
-- of each module as this load read it and [files] the trap-site file of each:
-- a changed unit that is not what the plan was made from, or not where the
-- record has it, ends the attempt.  The process ends here: with 0 when the
-- manifest is written, and otherwise with another status and nothing written
-- but units in the store, each under the key of what it was lowered from.
export
emitPart : String ->
  PartPlan ->
  PassConfig ->
  RuntimeExternDomain ->
  ProgramFacts ->
  OrdMap String ->
  List (String, String) ->
  List (String, List Decl) ->
  <IO> Unit
emitPart dir plan config domain facts sources files units =
  let record = plan.ppRecord
  let srcName = plan.ppSource
  let part = match reverse units
    _ :: others => reverse others
    [] => []
  let asPlanned =
    all
      (mid =>
        isSome (omLookup mid sources)
          && omLookup mid sources == omLookup mid plan.ppStore.storeSources
          && find ((m, _) => m == mid) files
            == find ((m, _) => m == mid) record.prFiles)
      plan.ppChanged
  -- A changed module may declare other types than the record was planned
  -- over.  An id is a function of the set of names
  -- (`backend.package_identity.assignIds`), so the part is planned over the
  -- names an emission of the program would be: those the record holds for the
  -- modules that are kept, and those the changed modules declare now.  It
  -- stands only while each name of a kept module keeps the id its unit was
  -- lowered with; a type of a changed module that takes another id tells its
  -- readers so (`toldDecls`), or moves its module's interface digest.
  let changed = omFromNames plan.ppChanged omEmpty
  let keptNames =
    filter (name => not (omHasKey (typeModule name) changed)) record.prTypes
  let typeNames =
    keptNames
      ++ omKeys
        (omFromNames
          (map
            snd
            (buildCtorToType
              (flatMap
                ((mid, decls) => if omHasKey mid changed then decls else [])
                part)))
          omEmpty)
  let files = map snd record.prFiles
  let planned = match (
    planNamedIdentity record.prTypes files,
    planNamedIdentity typeNames files,
  )
    (Some before, Some now) if all
      (name => omLookup name before.types == omLookup name now.types)
      keptNames => Some now
    _ => None
  match planned
    None if asPlanned =>
      gaveUp
        dir
        "the types of the changed modules move the id of a type another module declares"
    Some identity if asPlanned =>
      let closures = importClosures "" part
      let privy = privyTo facts.pfSibling closures (map fst part)
      let run = UnitRun {
        runDir = dir,
        runRequirement = RawUnchecked,
        runProfile = None,
        runConfig = { config | wholeProgram = False, lint = LintNever },
        runDomain = domain,
        runSource = srcName,
        runUnits = part,
        runEntry = "",
        runIdentity = identity,
        runClosures = closures,
        runSorted =
          sortOn
            ((mid, _) =>
              (omSize (optionOr omEmpty (omLookup mid closures)), mid))
            part,
        runStore = Some plan.ppStore,
        runKeyConfig = plan.ppKeyConfig,
        runFiles =
          fold
            (acc (mid, file) => omInsert mid file acc)
            omEmpty
            record.prFiles,
        runBodyLimit = bodyLimitOfEnv (),
        runTypeNames = typeNames,
        runFileList = record.prFiles,
        runParsed = [],
        runPrivy = privy,
        runSubjects = subjectsOf privy,
        runBrought = broughtNames part,
        runBroughtParsed = omEmpty,
      }
      let kept =
        filter
          ((u : UnitRecord) => not (any (== u.recMid) plan.ppChanged))
          record.prUnits
      let start = UnitState {
        stOuts = omEmpty,
        stKept = omEmpty,
        stStored =
          fold
            (acc (u : UnitRecord) => omInsert u.recMid u.recKey acc)
            omEmpty
            kept,
        stIfaces =
          fold
            (acc (u : UnitRecord) => omInsert u.recMid u.recIface acc)
            omEmpty
            kept,
        stBodies = omEmpty,
        stShared = omEmpty,
        stBodyUnits = omEmpty,
        stFacts = facts,
        stFiles = [],
        stEntry = "",
        stEntryReads = record.prEntryReads,
      }
      partFrom
        run
        plan
        (filter ((mid, _) => any (== mid) plan.ppChanged) run.runSorted)
        start
    _ => gaveUp dir "a changed module is not the one the part was planned from"

-- The source digest of each of [mods] and of the prelude, as this process
-- loaded them; empty with no store.
export
loadedDigests : Option (String, String) ->
  List (String, String, List Decl) ->
  <IO> OrdMap String
loadedDigests prelude mods = match unitStoreOfEnv prelude mods
  Some store => store.storeSources
  None => omEmpty

-- Run [attempt] on [plan], which ends its process with 0 when it emitted the
-- units of the plan it is given, in a process of its own, and print what it
-- wrote to standard error and the entry's recorded IR when it did: an
-- attempt that did not emit says nothing, and the emission of the program
-- says it.  An attempt that found
-- units reading what a changed one tells otherwise leaves their names in [dir],
-- and is made again with them in the part.  Whether an attempt emitted: when
-- none did, nothing was printed and the caller emits the program.
export
attemptPart : String ->
  PartPlan ->
  (PartPlan -> <IO, FFI "c"> Unit) ->
  <IO, FFI "c"> Bool
attemptPart dir plan attempt = go partRounds plan
  where
    go rounds current =
      attempted (writeFile (askedPath dir) "")
      attempted (writeFile (whyPath dir) "")
      attempted (writeFile (unservedPath dir) "")
      let pid = medakaUnitTryTo (saidPath dir)
      if pid == 0 then
        attempt current
        medakaUnitExit 1
        False
      else if pid > 0 && medakaUnitTried pid == 0 then
        ePutStr (optionOr "" (toOption (readFile (saidPath dir))))
        ePutStrLn (partSaid plan current)
        putStr current.ppEntryText
        True
      else if pid <= 0 then
        False
      else match readFile (unservedPath dir)
        Ok mid if mid /= "" =>
          againUnserved mid
          False
        _ => widened rounds current
    widened rounds current = match joining current (askedPath dir)
      Ok (Some wider) if rounds > 1 => go (rounds - 1) wider
      Ok (Some _) =>
        whole "units still read what moved after \{debug partRounds} attempts"
      -- An attempt that left no reason ended at an error in its modules,
      -- which the emission of the whole program reports.
      Ok None => match readFile (whyPath dir)
        Ok why if why /= "" => whole why
        _ => False
      Err why => whole why
    whole why =
      wholeSaid why
      False

-- [plan] with the units the attempt on it asked for, named in the file [path]:
-- none when it asked for none, and the reason when one of them is no recorded
-- unit or the part would pass `partWidest`.
joining : PartPlan -> String -> <IO> Result String (Option PartPlan)
joining plan path = match readFile path
  Ok text =>
    let recorded =
      omFromNames
        (map (u => (u : UnitRecord).recMid) plan.ppRecord.prUnits)
        omEmpty
    let asked =
      filter
        (mid => not (any (== mid) plan.ppChanged))
        (omKeys (omFromNames (filter (/= "") (fileLines text)) omEmpty))
    if isEmpty asked then
      Ok None
    else if not (all (mid => omHasKey mid recorded) asked) then
      Err "a unit that read what moved is not in the record"
    else if length plan.ppChanged + length asked > partWidest then
      Err
        "\{debug (length asked)} more units read what moved (\{someOf asked}), and a part holds at most \{debug partWidest}"
    else
      Ok (Some ({ plan | ppChanged = plan.ppChanged ++ asked }))
  Err _ => Ok None

-- What an emission says of the part [lowered], which grew from [plan].
partSaid : PartPlan -> PartPlan -> String
partSaid plan lowered =
  let changed = join ", " plan.ppChanged
  match filter (mid => not (any (== mid) plan.ppChanged)) lowered.ppChanged
    [] =>
      "units: \{changed} changed since the last emission, and no other unit is lowered again"
    readers =>
      "units: \{changed} changed since the last emission; \{join ", " readers} read what moved and are lowered again, and no other unit is"

-- Lower the changed units left, each after the changed units it sees, and
-- finish the part when none is left.
partFrom : UnitRun ->
  PartPlan ->
  List (String, List Decl) ->
  UnitState ->
  <IO> Unit
partFrom run plan pending start = go pending start []
  where
    go [] state asked =
      if not (all (mid => omHasKey mid state.stStored) plan.ppChanged) then
        gaveUp run.runDir "a unit of the part took no key"
      else if isEmpty asked then
        finishPart run plan state
      else
        attempted (writeFile (askedPath run.runDir) (joinNl asked ++ "\n"))
        stageExit 1
    go ((mid, decls) :: rest) state0 asked =
      match find ((u : UnitRecord) => u.recMid == mid) plan.ppRecord.prUnits
        Some recorded =>
          let visible = visibleTo run mid
          -- The record gives a kept unit's key, and its file its bodies.
          let state =
            withBodiesOf run (filter (/= mid) (map fst visible)) state0
          let weak = weakKey run state mid decls
          let key = heldKey run state mid weak
          let next =
            after => match (
              omLookup mid after.stIfaces,
              omLookup mid after.stStored,
            )
              (Some digest, Some now) if digest
                == recorded.recIface =>
                match readersOf run plan mid recorded.recKey now
                  Ok readers => go rest after (readers ++ asked)
                  Err why => gaveUp run.runDir "\{why} \{mid} tells otherwise"
              _ =>
                gaveUp
                  run.runDir
                  "\{mid} hands every unit that sees it something else"
          match (storedUnit run key, key, weak)
            (Some (_, handed), Some k, _) =>
              next (withStored mid k handed state)
            (_, _, Some _) => match readFor run mid visible state
              Err _ =>
                gaveUp run.runDir "the store does not hold what \{mid} sees"
              Ok ready => lowerOne run None (mid, decls) visible weak next ready
            _ => gaveUp run.runDir "\{mid} is lowered under no key"
        None => gaveUp run.runDir "\{mid} is no unit of the last emission"

-- The units the part does not lower that see the changed unit [mid] and read
-- a name it tells otherwise under the key [was] than under [now]: the key of
-- every other such unit stands as recorded, and each of these is lowered again
-- for its own.  A unit that does not see [mid] has no answer of it in its key
-- (`answerTo`), whatever names it read.  An error when the entry read such a
-- name, whose IR the part does not print, or when the store does not hold
-- what a key handed on: the start of a sentence that ends with the unit.  A
-- unit whose reads the store does not hold is taken to have asked.
readersOf : UnitRun ->
  PartPlan ->
  String ->
  String ->
  String ->
  <IO> Result String (List String)
readersOf run plan mid was now = match run.runStore
  Some store if was /= now =>
    let (_, _, _, before) = storedFiles store was
    let (_, _, _, after) = storedFiles store now
    match (readSealed before, readSealed after)
      (Some a, Some b) =>
        let moved =
          movedBodies (handedOf a).handedBodies (handedOf b).handedBodies
        if omSize moved == 0 then
          Ok []
        else if any
          (name => omHasKey name moved)
          plan.ppRecord.prEntryReads then
          Err "the entry \{plan.ppRecord.prEntry} read what"
        else
          let asked =
            filterMap
              ((u : UnitRecord) =>
                if any (== u.recMid) plan.ppChanged then
                  None
                else match readSealed (readsPath store u.recKey)
                  Some text if not
                    (any (name => omHasKey name moved) (fileLines text)) => None
                  _ => Some u.recMid)
              plan.ppRecord.prUnits
          if isEmpty asked then
            Ok []
          else
            let sees = plan.ppSees ()
            Ok
              (filter
                (reader =>
                  omHasKey mid (optionOr omEmpty (omLookup reader sees)))
                asked)
      _ => Err "the store does not hold what"
  Some _ => Ok []
  None => Err "there is no store to say what"

-- The names whose digest differs between [was] and [now], or that one of them
-- lacks.
movedBodies : List (String, String) -> List (String, String) -> OrdMap Unit
movedBodies was now =
  let before = omFromPairs was omEmpty
  let after = omFromPairs now omEmpty
  omFromNames
    (filter
      (name => omLookup name before /= omLookup name after)
      (map fst was ++ map fst now))
    omEmpty

-- Write the manifest and the record of the program of [plan] with its changed
-- units as [state] holds them.
finishPart : UnitRun -> PartPlan -> UnitState -> <IO> Unit
finishPart run plan state =
  let record = plan.ppRecord
  let units =
    map
      ((u : UnitRecord) => match (
        omLookup u.recMid plan.ppStore.storeSources,
        omLookup u.recMid state.stStored,
      )
        (Some source, Some key) if any
          (== u.recMid)
          plan.ppChanged =>
          match find ((mid, _, _) => mid == u.recMid) plan.ppLinks
            Some (_, imports, sees) => { u |
              recSource = source,
              recKey = key,
              recImports = imports,
              recSees = sees,
            }
            None => { u | recSource = source, recKey = key }
        _ => u)
      record.prUnits
  match writePartManifest run.runDir plan state.stStored
    Err _ => stageExit 1
    Ok _ =>
      -- The entry's IR is written with the record: the plan may be from a
      -- pair the tree was handed, and the store then holds no file of it.
      let now = { record | prUnits = units, prTypes = run.runTypeNames }
      writeRecord
        plan.ppStore
        plan.ppKeyConfig
        plan.ppSource
        now
        (Some plan.ppEntryText)
      writeBase run.runDir plan.ppStore plan.ppKeyConfig now plan.ppEntryText
      stageExit 0
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "clausesRefs" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "PackageIdentity" false) (mem "planNamedIdentity" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackagePlan" false) (mem "planPackage" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitWarnedEnv" false) (mem "siblingStandInsEnv" false) (mem "siblingTargetEnv" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "SiblingPair" false) (mem "bareDecl" false) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "ObservedParts" false) (mem "TypedPart" false) (mem "broughtNames" false) (mem "observedDecls" false) (mem "observedParts" false) (mem "typeAloneNames" false) (mem "typeName" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "bindersAsked" false) (mem "bodiesRead" false) (mem "bodyReads" false) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "exposeBodies" false) (mem "LinkedBinding" true) (mem "LinkedRows" true) (mem "LinkedUnfolding" true) (mem "linkedRowsOf" false) (mem "notingReads" false) (mem "siteRef" false) (mem "siteRefOf" false) (mem "UnfoldTarget" true) (mem "unitRows" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerUnit" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false) (mem "unfoldingRows" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Reader" false) (mem "Writer" false) (mem "decodeStream" false) (mem "encodeStream" false) (mem "rStr" false) (mem "wStr" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "foldExpr" false) (mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false) (mem "renumberUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "mergedUnitFacts" false) (mem "decodeUnitFacts" false) (mem "encodeUnitFacts" false) (mem "namedUnitFacts" false) (mem "restOfUnitFacts" false) (mem "unitFactsAmong" false) (mem "unitImplHeads" false))))
(DUse false (UseGroup ("backend" "llvm_emit_units") ((mem "emitUnit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "keys" false "hashKeys"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "range" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false) (mem "identifierTokens" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "addBinderRows" false) (mem "binderRowIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DTypeSig false "unitDeclarations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "unitDeclarations" ((PVar "mid") (PVar "units")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "==" (EVar "other") (EVar "mid")) (EVar "decls") (EApp (EApp (EVar "filter") (EVar "bodiless")) (EVar "decls"))))) (EVar "units")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bodiless" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bodiless") (EVar "inner")))
(DFunDef false "bodiless" ((PRec "DData" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "bodiless" (PWild) (EVar "False"))
(DTypeSig false "importClosures" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "importClosures" ((PVar "entry") (PVar "units")) (EBlock (DoLet false false (PVar "every") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "every") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "set") (PVar "dep")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "acc")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "more"))) (EVar "set"))) (arm (PCon "None") () (EVar "set"))))) (EApp (EApp (EVar "omFromNames") (EListLit (EVar "mid") (ELit (LString "core")))) (EVar "omEmpty"))) (EApp (EVar "useModuleIds") (EVar "decls"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "seen")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units")))))
(DData Private "UnitOut" () ((variant "UnitOut" (ConNamed (field "outRows" (TyCon "UnitRows")) (field "outFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig false "rowsOver" (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyCon "LinkedRows")))
(DFunDef false "rowsOver" ((PVar "outs")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EFieldAccess (EAnnot (EVar "out") (TyCon "UnitOut")) "outRows"))) (EVar "outs"))) (DoExpr (EApp (EApp (EApp (EVar "exposeBodies") (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBindings"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urInstances"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urUnfoldings"))) (EVar "rows")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBinds"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urEntries"))) (EVar "rows"))))))
(DTypeSig false "planBindings" (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "LinkedBinding"))))
(DFunDef false "planBindings" ((PVar "described")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EVar "described") "bindings")))
(DTypeSig false "exposed" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "exposed" ((PVar "run") (PVar "declarations") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "omEmpty"))) (DoLet false false (PVar "within") (ELam ((PVar "nodes")) (EMatch (EFieldAccess (EVar "run") "runBodyLimit") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "limit")) () (EBinOp "<=" (EVar "nodes") (EVar "limit")))))) (DoExpr (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PAs "clauses" (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild)) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "kept"))) (EApp (EVar "within") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))))) (arm PWild () (EVar "False"))))) (EVar "binds")) (EApp (EApp (EVar "filter") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body")))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body"))))))) (EVar "impls")))))))
(DData Private "Sited" () ((variant "Sited" (ConNamed (field "sitedBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "sitedEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "sitedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "sitedTables" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))))))) ())
(DTypeSig false "sited" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyCon "Sited")))))))
(DFunDef false "sited" ((PVar "mid") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "binds")) (fa "sitedEntries" (EVar "entries")) (fa "sitedUnfoldings" (EVar "unfoldings")) (fa "sitedTables" (EListLit)))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "tables") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "at") (ELam ((PVar "table")) (EApp (EApp (EApp (EVar "siteIn") (EVar "known")) (EVar "tables")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "")))))) (DoLet false false (PVar "sitedBinds") (EApp (EApp (EVar "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EVar "mapBindLocs") (EApp (EVar "at") (EVar "name"))) (EVar "b")))) (EVar "binds"))) (DoLet false false (PVar "sitedEntries") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString ""))))) (EVar "entry")))) (EVar "entries"))) (DoLet false false (PVar "sitedUnfoldings") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EVar "name"))) (EVar "row"))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (EVar "row")))))) (EVar "unfoldings"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "tables"))) (DoExpr (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "sitedBinds")) (fa "sitedEntries" (EVar "sitedEntries")) (fa "sitedUnfoldings" (EVar "sitedUnfoldings")) (fa "sitedTables" (EApp (EApp (EVar "map") (ELam ((PVar "table")) (ETuple (EVar "table") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EVar "held"))))))) (EApp (EVar "omKeys") (EVar "held"))))))))))
(DTypeSig false "siteIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))))
(DFunDef false "siteIn" ((PVar "known") (PVar "tables") (PVar "table") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "siteRefOf") (EVar "loc"))) (EVar "loc") (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (EVar "noDeclLoc") (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "known")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "siteRef") (EVar "table")) (EVar "index"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EUnOp "!" (EVar "tables"))))) (DoLet false false (PVar "index") (EApp (EVar "listLen") (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EVar "index")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tables")) (EApp (EApp (EApp (EVar "omInsert") (EVar "table")) (EBinOp "::" (EVar "loc") (EVar "sites"))) (EUnOp "!" (EVar "tables"))))) (DoExpr (EApp (EApp (EVar "siteRef") (EVar "table")) (EVar "index")))))))))))
(DTypeSig false "freshened" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "freshened" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "BinderId" (PVar "m") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (EVar "acc") (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EVar "freshBinderId") (EVar "m"))) (EVar "acc"))))) (EVar "BM.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EVar "optionOr") (EVar "bid")) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table"))))))) (EVar "rows")))))
(DTypeSig false "canonical" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "canonical" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PTuple (PVar "table") PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "acc") (PVar "next")) (PCon "BinderId" PWild (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (ETuple (EVar "acc") (EVar "next")) (ETuple (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "next")) (EVar "acc")) (EBinOp "+" (EVar "next") (ELit (LInt 1))))))) (ETuple (EVar "BM.empty") (ELit (LInt 0)))) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" (PVar "m") (PVar "n")) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EVar "BinderId") (EVar "m")) (EVar "ordinal"))) (arm (PCon "None") () (EVar "bid"))))))) (EVar "rows")))))
(DTypeSig false "exposedBodyLimit" (TyCon "Int"))
(DFunDef false "exposedBodyLimit" () (EVar "inlineBudget"))
(DTypeSig false "bodyLimitOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "bodyLimitOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "stringToInt") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "exposedBodyLimit")))))
(DData Public "UnitStore" () ((variant "UnitStore" (ConNamed (field "storeDir" (TyCon "String")) (field "storeCompiler" (TyCon "String")) (field "storeSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "storePaths" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "unitStoreEnv" (TyCon "String"))
(DFunDef false "unitStoreEnv" () (ELit (LString "MEDAKA_UNIT_STORE")))
(DTypeSig true "unitStoreOfEnv" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "UnitStore"))))))
(DFunDef false "unitStoreOfEnv" ((PVar "prelude") (PVar "mods")) (EBlock (DoLet false false (PVar "compiler") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_COMPILER"))) (arm (PCon "Some" (PVar "named")) ((GBool (EBinOp "/=" (EVar "named") (ELit (LString ""))))) (EVar "named")) (arm PWild () (EApp (EVar "buildFingerprint") (ELit LUnit))))) (DoExpr (EMatch (ETuple (EApp (EVar "getEnv") (EVar "unitStoreEnv")) (EVar "prelude")) (arm (PTuple (PCon "Some" (PVar "dir")) (PCon "Some" (PVar "texts"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "/=" (EVar "compiler") (ELit (LString "")))))) (EBlock (DoLet false false (PTuple (PVar "runtimeText") (PVar "coreText")) (EVar "texts")) (DoLet false false (PVar "scratch") (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (EVar "siblingTargetEnv"))) (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "siblingStandInsEnv"))) (ELit (LString "")))) (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PTuple PWild (PVar "entry") PWild) PWild) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "dirname") (EVar "entry")) (ELit (LString "/"))))) (arm (PList) () (EVar "None"))) (EVar "None"))) (DoLet false false (PVar "isKept") (ELam ((PVar "path")) (EMatch (EVar "scratch") (arm (PCon "Some" (PVar "under")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "under")) (EVar "path")))) (arm (PCon "None") () (EVar "True"))))) (DoExpr (EApp (EVar "Some") (ERecordCreate "UnitStore" ((fa "storeDir" (EVar "dir")) (fa "storeCompiler" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "compiler"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "externsDigest") (EVar "runtimeText")))) (ELit (LString "")))) (fa "storeSources" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "path") PWild)) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "isKept") (EVar "path")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "text"))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "core"))) (EApp (EVar "sha256Hex") (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "runtimeText")) (EApp (EVar "sha256Hex") (EVar "coreText"))))) (EVar "omEmpty"))) (EVar "mods"))) (fa "storePaths" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "path") PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "path")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "externsDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "externsDigest" ((PVar "runtimeText")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "l"))))) (EApp (EVar "fileLines") (EVar "runtimeText"))))))
(DTypeSig false "weakKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "weakKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "decls")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "filterMap") (ELam ((PVar "other")) (EApp (EApp (EVar "map") (ELam ((PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces"))))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "==" (EApp (EVar "length") (EVar "seen")) (EApp (EVar "length") (EVar "others"))))) (EApp (EVar "Some") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "mdk-unit-12")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EFieldAccess (EVar "run") "runKeyConfig") "kcUnit") (EVar "mid") (EVar "source")) (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls"))) (EVar "seen")))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "strongKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "strongKey" ((PVar "weak") (PVar "reads") (PVar "answer")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "::" (EVar "weak") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "name")))) (ELit (LString ""))))) (EVar "reads"))))))
(DTypeSig false "answerTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "answerTo" ((PVar "run") (PVar "state") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (ELam ((PVar "name")) (EIf (EApp (EVar "isShared") (EVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stShared")) (arm (PCon "Some" (PVar "owners")) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "owner") PWild)) (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EApp (EVar "BM.entries") (EVar "owners")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "found")) (ELit (LString "-")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EVar "found"))))))) (arm (PCon "None") () (ELit (LString "-")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stBodies")) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "digest"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EVar "digest")) (arm PWild () (ELit (LString "-")))))))))
(DTypeSig false "functionRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "functionRead" ((PVar "name")) (EBinOp "++" (ELit (LString "b:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "entryRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "entryRead" ((PVar "key")) (EBinOp "++" (ELit (LString "e:")) (EApp (EVar "plainName") (EVar "key"))))
(DTypeSig false "rowRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowRead" ((PVar "name")) (EBinOp "++" (EIf (EApp (EVar "isCopyName") (EVar "name")) (ELit (LString "c:")) (ELit (LString "r:"))) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "symbolRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "symbolRead" ((PVar "symbol")) (EBinOp "++" (ELit (LString "s:")) (EApp (EVar "plainName") (EVar "symbol"))))
(DTypeSig false "signatureRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "signatureRead" ((PVar "name")) (EBinOp "++" (ELit (LString "t:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "typeRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeRead" ((PVar "name")) (EBinOp "++" (ELit (LString "d:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "heldRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "heldRead" ((PVar "name")) (EBinOp "++" (ELit (LString "k:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "headRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headRead" ((PVar "head")) (EBinOp "++" (ELit (LString "h:")) (EApp (EVar "plainName") (EVar "head"))))
(DTypeSig false "keptRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keptRead" ((PVar "mid")) (EBinOp "++" (ELit (LString "w:")) (EApp (EVar "plainName") (EVar "mid"))))
(DTypeSig false "isShared" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isShared" ((PVar "read")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "s:"))) (EVar "read")) (EApp (EApp (EVar "startsWith") (ELit (LString "t:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "d:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "k:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "h:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "c:"))) (EVar "read"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "text")) (EIf (EApp (EVar "plainField") (EVar "text")) (EVar "text") (EBinOp "++" (ELit (LString "#")) (EApp (EVar "sha256Hex") (EVar "text")))))
(DTypeSig false "candidatesPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "candidatesPath" ((PVar "store") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".keys"))))
(DTypeSig false "candidateLimit" (TyCon "Int"))
(DFunDef false "candidateLimit" () (ELit (LInt 8)))
(DTypeSig false "sealed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sealed" ((PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EVar "text")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))
(DTypeSig false "readSealed" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readSealed" ((PVar "path")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "splitOnce") (ELit (LString "\n")))) (EApp (EVar "readFile") (EVar "path"))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "digest") (PVar "text")))) ((GBool (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "text")) (EVar "digest")))) (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EVar "None"))))
(DTypeSig false "irDigestPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "irDigestPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".sum"))))
(DTypeSig false "readsPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "readsPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".reads"))))
(DTypeSig false "knowsBodies" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "knowsBodies" ((PVar "run") (PVar "state") (PVar "mid")) (EApp (EApp (EVar "all") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures"))))))
(DTypeSig false "heldKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "heldKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "find") (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "fileLines") (EVar "text")))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isHeld" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "isHeld" ((PVar "store") (PVar "weak") (PVar "answer") (PVar "candidate")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "candidate"))) (arm (PCon "Some" (PVar "reads")) () (EBinOp "==" (EApp (EApp (EApp (EVar "strongKey") (EVar "weak")) (EApp (EVar "fileLines") (EVar "reads"))) (EVar "answer")) (EVar "candidate"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "claimedKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "claimedKey" ((PVar "run") (PVar "claims") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm (PCon "None") () (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (arm (PCon "Ok" (PVar "key")) ((GBool (EApp (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (EVar "key")))) (EApp (EVar "Some") (EVar "key"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "claimKeyPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "claimKeyPath" ((PVar "claims") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".key"))))
(DTypeSig false "fileLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "text")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text"))))
(DTypeSig false "restDigest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "String"))))))))))
(DFunDef false "restDigest" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "rowsText") (PVar "factsText") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "identityRowsBut") (EVar "headless")) (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls")) (EListLit (EApp (EVar "sha256Hex") (EVar "rowsText")) (EApp (EVar "sha256Hex") (EVar "factsText")) (EApp (EVar "sha256Hex") (EVar "observed")))) (EVar "mentioned")))))
(DData Private "Handed" () ((variant "Handed" (ConNamed (field "handedDigest" (TyCon "String")) (field "handedBodies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig false "handedText" (TyFun (TyCon "Handed") (TyCon "String")))
(DFunDef false "handedText" ((PVar "handed")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EFieldAccess (EVar "handed") "handedDigest") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EFieldAccess (EVar "handed") "handedBodies")))) (ELit (LString "\n"))))
(DTypeSig false "handedOf" (TyFun (TyCon "String") (TyCon "Handed")))
(DFunDef false "handedOf" ((PVar "text")) (EMatch (EApp (EVar "fileLines") (EVar "text")) (arm (PCons (PVar "digest") (PVar "rest")) () (ERecordCreate "Handed" ((fa "handedDigest" (EVar "digest")) (fa "handedBodies" (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "name") (PVar "body")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "body")))) (arm PWild () (EVar "None"))))) (EVar "rest")))))) (arm (PList) () (ERecordCreate "Handed" ((fa "handedDigest" (ELit (LString ""))) (fa "handedBodies" (EListLit)))))))
(DTypeSig false "bodilessRows" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "bodilessRows" ((PVar "rows")) (ERecordUpdate (EVar "rows") ((fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DTypeSig false "noRows" (TyCon "UnitRows"))
(DFunDef false "noRows" () (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DTypeSig false "ownedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ownedBy" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "encodePair") (EVar "mid")) (ELit (LString "")))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "name")))))))
(DTypeSig false "toldByName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "toldByName" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownedBy") (EVar "mid"))) (DoExpr (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "own") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))))))
(DTypeSig false "isCopyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCopyName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "$"))) (EVar "name")) (EApp (EVar "not") (EApp (EVar "isOwnedName") (EVar "name")))))
(DTypeSig false "isOwnedName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOwnedName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EApp (EApp (EVar "contains") (ELit (LString "__"))) (EVar "name"))))
(DTypeSig false "bareName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "__"))) (EVar "name")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (arm (PCon "None") () (EVar "name"))) (EVar "name")))
(DTypeSig false "restRows" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyCon "UnitRows"))))
(DFunDef false "restRows" ((PVar "owned") (PVar "rows")) (EBlock (DoLet false false (PVar "bodiless") (EApp (EVar "bodilessRows") (EVar "rows"))) (DoExpr (ERecordUpdate (EVar "bodiless") ((fa "urBindings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EVar "owned") (EVar "name")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True")))))) (EFieldAccess (EVar "rows") "urUnfoldings"))))))))
(DTypeSig false "namedItems" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "namedItems" ((PVar "owned") (PVar "rows") (PVar "told")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EIf (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "lbName")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "lbName")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBindings"))) (DoLet false false (PVar "unfoldings") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) ((GBool (EApp (EVar "owned") (EVar "name")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoLet false false (PTuple (PVar "named") (PVar "symbols")) (EApp (EApp (EVar "namedUnitFacts") (EVar "owned")) (EVar "told"))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "omFromPairs") (EVar "named")) (EVar "omEmpty"))) (DoLet false false (PVar "names") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "omKeys") (EVar "bindings")) (EApp (EVar "omKeys") (EVar "unfoldings"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "named")))) (EVar "omEmpty")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "rowRead") (EVar "name")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bindings")))) (fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "unfoldings"))))))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "facts"))))))))) (EVar "names")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "symbol") (PVar "text"))) (ETuple (EApp (EVar "symbolRead") (EVar "symbol")) (EApp (EVar "sha256Hex") (EVar "text"))))) (EVar "symbols"))))))
(DTypeSig false "headItems" (TyFun (TyCon "String") (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "headItems" ((PVar "mid") (PVar "rows")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EBlock (DoLet false false (PVar "byHead") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "head")) (EApp (EApp (EApp (EVar "omInsert") (EVar "head")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "inner"))) (EListLit (EVar "row")))) (EVar "inner")))) (EVar "acc")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding"))))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "head")) (ETuple (EApp (EVar "headRead") (EVar "head")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "byHead"))))))))))) (EApp (EVar "omKeys") (EVar "byHead")))))))
(DTypeSig false "toldDecls" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "toldDecls" ((PVar "run") (PVar "mid") (PVar "decls0")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls0"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ETuple (EListLit) (EApp (EApp (EApp (EVar "observedDecls") (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (EListLit) (EVar "omEmpty")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EFieldAccess (EVar "run") "runBrought")) (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "decl")) (EMatch (ETuple (EApp (EVar "typeName") (EVar "decl")) (EApp (EVar "buildCtorToType") (EListLit (EVar "decl")))) (arm (PTuple (PCon "Some" (PVar "name")) (PCons (PTuple PWild (PVar "word")) PWild)) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "word")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EVar "decls"))) (DoLet false false (PVar "wordOf") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "part") "tpType")) (EVar "words")))))) (DoLet false false (PVar "typed") (ELam ((PVar "shown")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EBlock (DoLet false false (PVar "digest") (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "part") "tpText") (EApp (EVar "debug") (EApp (EApp (EVar "omLookup") (EApp (EVar "wordOf") (EVar "part"))) (EFieldAccess (EFieldAccess (EVar "run") "runIdentity") "types")))))) (EApp (EVar "sha256Hex") (EFieldAccess (EVar "part") "tpText")))) (DoLet false false (PVar "names") (EIf (EApp (EVar "not") (EVar "shown")) (EFieldAccess (EVar "part") "tpNames") (EIf (EFieldAccess (EVar "part") "tpShown") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "part") "tpNames")) (EListLit)))) (DoLet false false (PVar "named") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "shown") (EFieldAccess (EVar "part") "tpHeadless")) (EFieldAccess (EVar "part") "tpExported")) (EListLit (EApp (EVar "bareName") (EFieldAccess (EVar "part") "tpType"))) (EListLit))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EVar "digest")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "named") (EVar "names"))) (EVar "omEmpty"))))))))) (EFieldAccess (EVar "parts") "opTyped")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EVar "signatureRead") (EApp (EVar "bareName") (EVar "name"))) (EApp (EVar "sha256Hex") (EVar "text"))))) (EFieldAccess (EVar "parts") "opSigned")) (EApp (EApp (EVar "toldUnder") (EVar "typeRead")) (EApp (EVar "typed") (EVar "True")))) (EApp (EApp (EVar "toldUnder") (EVar "heldRead")) (EApp (EVar "typed") (EVar "False")))) (EFieldAccess (EVar "parts") "opRest") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "signatureRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opMentions"))) (EVar "omEmpty")))) (EApp (EApp (EVar "map") (EVar "typeRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opWords"))) (EVar "omEmpty"))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "Some") (EApp (EVar "wordOf") (EVar "part"))) (EVar "None"))))) (EFieldAccess (EVar "parts") "opTyped"))) (EVar "omEmpty")))))))))
(DTypeSig false "toldUnder" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "toldUnder" ((PVar "read") (PVar "items")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "items"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "read") (EVar "name")) (EMatch (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName"))) (arm (PList (PVar "one")) () (EVar "one")) (arm (PVar "several") () (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "reverse") (EVar "several"))))))))) (EApp (EVar "omKeys") (EVar "byName"))))))
(DTypeSig false "bodyDigests" (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "bodyDigests" ((PVar "rows")) (EBlock (DoLet false false (PVar "byOrdinal") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EMatch (EFieldAccess (EVar "row") "brId") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EVar "acc"))))))) (EVar "BM.empty")) (EFieldAccess (EVar "rows") "urBinders"))) (DoLet false true (PVar "digest") (ELam ((PVar "binds")) (ELam ((PVar "entries")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EVar "binds")) (fa "urEntries" (EVar "entries")) (fa "urBinders" (EApp (EApp (EVar "filterMap") (ELam ((PCon "BinderId" PWild (PVar "n"))) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "byOrdinal")))) (EApp (EApp (EVar "bodyBinderIds") (EVar "binds")) (EVar "entries")))))))))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "bind")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "bind"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "bind")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBinds"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryArityKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (EListLit (EVar "ent")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urEntries"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "functionRead") (EVar "name")) (EApp (EApp (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "named")))) (EListLit))))) (EApp (EVar "omKeys") (EVar "named"))) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EApp (EVar "entryRead") (EVar "key")) (EApp (EApp (EVar "digest") (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups"))))))) (EApp (EVar "omKeys") (EVar "groups")))))))
(DTypeSig false "identityRows" (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "identityRows" () (EApp (EVar "identityRowsBut") (EVar "omEmpty")))
(DTypeSig false "identityRowsBut" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "identityRowsBut" ((PVar "left") (PVar "identity") (PVar "files") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "numbered") (ELam ((PVar "table") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "types"))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "left"))))) (EApp (EVar "sort") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EVar "decls")))) (EVar "omEmpty")))))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (arm (PCon "Some" (PVar "file")) () (EListLit (EApp (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "files")) (EVar "file")))) (arm (PCon "None") () (EListLit)))))))
(DData Private "KeyConfig" () ((variant "KeyConfig" (ConNamed (field "kcUnit" (TyCon "String")) (field "kcProgram" (TyCon "String"))))) ())
(DTypeSig false "keyConfigOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "KeyConfig"))))
(DFunDef false "keyConfigOf" ((PVar "unit") (PVar "confine")) (ERecordCreate "KeyConfig" ((fa "kcUnit" (EVar "unit")) (fa "kcProgram" (EApp (EVar "joinNl") (EListLit (EVar "unit") (EVar "confine")))))))
(DTypeSig false "unconfined" (TyFun (TyCon "KeyConfig") (TyCon "KeyConfig")))
(DFunDef false "unconfined" ((PVar "keyConfig")) (EApp (EApp (EVar "keyConfigOf") (EFieldAccess (EVar "keyConfig") "kcUnit")) (ELit (LString ""))))
(DTypeSig false "configOf" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "KeyConfig"))))
(DFunDef false "configOf" ((PVar "config")) (EApp (EApp (EVar "keyConfigOf") (EApp (EVar "configText") (EVar "config"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "confineEmitEnv")))))
(DTypeSig false "configText" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "configText" ((PVar "config")) (EApp (EVar "joinNl") (EListLit (EApp (EVar "debug") (EFieldAccess (EVar "config") "interpreted")) (EApp (EVar "debug") (EFieldAccess (EVar "config") "jitted")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "noInline")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "config") "dumpAfter") (EListLit (ELit (LString "region sites")))) (EFieldAccess (EVar "config") "regionFunctions"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "targetProfileEnv"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMISSION_DESTINATION")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_MATRIX_DIR")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_VICTIM")))))))
(DTypeSig false "storedFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "storedFiles" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".ll"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".rows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".facts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".iface")))))))
(DTypeSig false "keptPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".kept"))))
(DTypeSig false "storedUnit" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Handed")))))))
(DFunDef false "storedUnit" ((PVar "run") (PVar "key")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rows") (PVar "facts") (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "fileExists") (EVar "ll")) (EApp (EVar "fileExists") (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")))) (EApp (EVar "fileExists") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "rows")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "facts")))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "ll") (EApp (EVar "handedOf") (EVar "text"))))) (EApp (EVar "readSealed") (EVar "iface"))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "readStored" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))
(DFunDef false "readStored" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PTuple PWild (PVar "rowsPath") (PVar "factsPath") PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "rowsPath")) (EApp (EVar "readSealed") (EVar "factsPath"))) (arm (PTuple (PCon "Some" (PVar "rowsText")) (PCon "Some" (PVar "factsText"))) () (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "rows")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "factsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": unreadable")))))))))
(DData Private "Kept" () ((variant "Kept" (ConNamed (field "keptRows" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "keptFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig false "keptText" (TyFun (TyCon "Kept") (TyCon "String")))
(DFunDef false "keptText" ((PVar "kept")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkkept1"))) (EApp (EApp (EVar "wKept") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EFieldAccess (EVar "kept") "keptRows")))))) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "kept") "keptFacts")))))
(DTypeSig false "wKept" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "wKept" ((PVar "rowsText") (PVar "factsText") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "rowsText"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "factsText")))))
(DTypeSig false "rKept" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "rKept" ((PVar "r")) (EBlock (DoLet false false (PVar "rowsText") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "factsText") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (ETuple (EVar "rowsText") (EVar "factsText")))))
(DTypeSig false "keptOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Kept"))))
(DFunDef false "keptOf" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkkept1"))) (EVar "rKept")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rowsText") (PVar "factsText")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitRows") (EVar "rowsText"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (ELam ((PVar "facts")) (EApp (EVar "Ok") (ERecordCreate "Kept" ((fa "keptRows" (EFieldAccess (EVar "rows") "urBindings")) (fa "keptFacts" (EVar "facts"))))))))))))))
(DTypeSig false "keptDigest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "keptDigest" ((PVar "mid") (PVar "decls") (PVar "text")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "observedDecls") (EApp (EApp (EVar "omFromNames") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test"))))) (EVar "omEmpty"))) (EVar "mid")) (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls")))) (DoExpr (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "sha256Hex") (EVar "whole")) (EApp (EVar "sha256Hex") (EVar "text"))))))))
(DTypeSig false "withKept" (TyFun (TyCon "Kept") (TyFun (TyCon "UnitOut") (TyCon "UnitOut"))))
(DFunDef false "withKept" ((PVar "kept") (PVar "out")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EBinOp "++" (EFieldAccess (EVar "rows") "urBindings") (EFieldAccess (EVar "kept") "keptRows")))))) (fa "outFacts" (EApp (EVar "mergedUnitFacts") (EListLit (EFieldAccess (EVar "out") "outFacts") (EFieldAccess (EVar "kept") "keptFacts")))))))))
(DTypeSig false "privyTo" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "privyTo" ((PVar "pairs") (PVar "closures") (PVar "mids")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (DoLet false false (PVar "subjects") (EApp (EApp (EVar "filterMap") (ELam ((PVar "pair")) (ELet false PWild (EAnnot (EVar "pair") (TyCon "SiblingPair")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (ELit (LString "core"))) (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (EVar "mid"))) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSubject")) (EVar "seen"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "pair") "spSibling") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSibling")) (EVar "seen")))) (EApp (EVar "Some") (EFieldAccess (EVar "pair") "spSubject")) (EVar "None"))))) (EVar "pairs"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "subjects")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "subjects")) (EVar "omEmpty")))) (EVar "acc"))))))) (EVar "omEmpty")) (EVar "mids")))
(DTypeSig false "subjectsOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "subjectsOf" ((PVar "privy")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "BM.entries") (EVar "privy")))) (EVar "omEmpty")))
(DData Private "UnitRun" () ((variant "UnitRun" (ConNamed (field "runDir" (TyCon "String")) (field "runRequirement" (TyCon "ManifestRequirement")) (field "runProfile" (TyApp (TyCon "Option") (TyCon "String"))) (field "runConfig" (TyCon "PassConfig")) (field "runDomain" (TyCon "RuntimeExternDomain")) (field "runSource" (TyCon "String")) (field "runUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runEntry" (TyCon "String")) (field "runIdentity" (TyCon "PackageIdentity")) (field "runClosures" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "runSorted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runStore" (TyApp (TyCon "Option") (TyCon "UnitStore"))) (field "runKeyConfig" (TyCon "KeyConfig")) (field "runFiles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "runBodyLimit" (TyApp (TyCon "Option") (TyCon "Int"))) (field "runTypeNames" (TyApp (TyCon "List") (TyCon "String"))) (field "runFileList" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "runParsed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runPrivy" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runSubjects" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "runBrought" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runBroughtParsed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Private "UnitState" () ((variant "UnitState" (ConNamed (field "stOuts" (TyApp (TyCon "OrdMap") (TyCon "UnitOut"))) (field "stKept" (TyApp (TyCon "OrdMap") (TyCon "Kept"))) (field "stStored" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stIfaces" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stBodies" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "stShared" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "stBodyUnits" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "stFacts" (TyCon "ProgramFacts")) (field "stFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "stEntry" (TyCon "String")) (field "stEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "withStored" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState"))))))
(DFunDef false "withStored" ((PVar "mid") (PVar "key") (PVar "handed") (PVar "state")) (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EVar "handed")) (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "key")) (EFieldAccess (EVar "state") "stStored")))))))
(DTypeSig false "withHanded" (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withHanded" ((PVar "mid") (PVar "handed") (PVar "state")) (ERecordUpdate (EVar "state") ((fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "handed") "handedDigest")) (EFieldAccess (EVar "state") "stIfaces"))) (fa "stBodies" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "mid") (EVar "digest"))) (EVar "acc"))))) (EFieldAccess (EVar "state") "stBodies")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stShared" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")) (EVar "acc")))) (EFieldAccess (EVar "state") "stShared")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stBodyUnits" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EFieldAccess (EVar "state") "stBodyUnits"))))))
(DTypeSig false "withBodiesOf" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "UnitState"))))))
(DFunDef false "withBodiesOf" (PWild (PList) (PVar "state")) (EVar "state"))
(DFunDef false "withBodiesOf" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (EApp (EVar "readSealed") (EVar "iface")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EApp (EVar "handedOf") (EVar "text"))) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "known") ((fa "stIfaces" (EFieldAccess (EVar "state") "stIfaces")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state"))))))) (arm PWild () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig true "emitUnits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "UnitStore")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))))
(DFunDef false "emitUnits" ((PVar "dir") (PVar "store") (PVar "requirement") (PVar "profile") (PVar "config") (PVar "domain") (PVar "facts") (PVar "srcName") (PVar "files") (PVar "parsed") (PVar "units")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons (PTuple (PVar "mid") PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "units"))))) (DoLet false false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config"))) (DoLet false false (PVar "bodyLimit") (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "files"))) (arm (PCon "None") () (EApp (EVar "refuse") (ELit (LString "units: the program has more types or files than ids")))) (arm (PCon "Some" (PVar "identity")) () (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (EVar "entry")) (EVar "units"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "requirement")) (fa "runProfile" (EVar "profile")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "units")) (fa "runEntry" (EVar "entry")) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "units"))) (fa "runStore" (EVar "store")) (fa "runKeyConfig" (EVar "keyConfig")) (fa "runFiles" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "file"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "file")) (EVar "acc")))) (EVar "omEmpty")) (EVar "files"))) (fa "runBodyLimit" (EVar "bodyLimit")) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EVar "files")) (fa "runParsed" (EVar "parsed")) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "units"))) (fa "runBroughtParsed" (EApp (EVar "broughtNames") (EVar "parsed")))))) (DoLet false false (PVar "start") (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stKept" (EVar "omEmpty")) (fa "stStored" (EVar "omEmpty")) (fa "stIfaces" (EVar "omEmpty")) (fa "stBodies" (EVar "omEmpty")) (fa "stShared" (EVar "omEmpty")) (fa "stBodyUnits" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit)) (fa "stEntry" (ELit (LString ""))) (fa "stEntryReads" (EListLit))))) (DoLet false false (PVar "jobs") (EApp (EVar "unitJobs") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "jobs") (ELit (LInt 1))) (EApp (EVar "isSome") (EVar "store"))) (EApp (EVar "not") (EApp (EVar "isRoundTrip") (ELit LUnit)))) (EApp (EApp (EApp (EApp (EVar "fillStore") (EVar "run")) (EVar "jobs")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EVar "entry")))) (EVar "units"))) (EVar "start")) (EVar "start"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (ELit (LInt 0))) (EVar "units")) (EVar "filled")))))))))
(DExtern false "medakaUnitFork" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitFailed" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitJoin" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DExtern false "medakaUnitTryTo" (TyFun (TyCon "String") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitTried" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DTypeSig false "unitJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitJobs" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_JOBS"))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "text"))))) (arm (PCon "None") () (ELit (LInt 1)))))
(DTypeSig false "fillStore" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "fillStore" ((PVar "run") (PVar "jobs") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "claims") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/claims."))) (EApp (EVar "$core.display") (EApp (EVar "processIdRaw") (ELit LUnit)))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "claims")) (arm (PCon "Err" PWild) () (EVar "state")) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))))) (DoLet false false (PVar "started") (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startWorker") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EVar "jobs")))) (DoLet false false (PVar "worked") (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoLet false false (PVar "joined") (EApp (EVar "medakaUnitJoin") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (arm (PCon "Ok" (PVar "mid")) () (EApp (EVar "againWithBodies") (EVar "mid"))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "started")) (EBinOp "/=" (EVar "joined") (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed")))) (DoExpr (EVar "worked"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "claim")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString "")))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "claims"))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EVar "claims")))) (DoExpr (ERecordUpdate (EVar "worked") ((fa "stFiles" (EListLit))))))))))))))
(DTypeSig false "attempted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))
(DFunDef false "attempted" (PWild) (ELit LUnit))
(DTypeSig false "startWorker" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Int")))))))
(DFunDef false "startWorker" ((PVar "run") (PVar "claims") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitFork") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 0)))) (DoExpr (ELit (LInt 0)))) (EVar "pid")))))
(DTypeSig false "work" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "work" ((PVar "run") (PVar "claims") (PVar "pending0") (PVar "state0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state")) (EVar "state")) (clause ((PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pass") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "attempt") (EVar "run")) (EVar "claims"))) (EApp (EApp (EApp (EApp (EVar "Pass") (EVar "state")) (EListLit)) (EListLit)) (EVar "False"))) (EVar "pending"))) (DoExpr (EIf (EFieldAccess (EVar "pass") "passMoved") (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")) (EMatch (EFieldAccess (EVar "pass") "passWaiting") (arm (PList) () (EFieldAccess (EVar "pass") "passState")) (arm (PVar "waiting") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "awaitStored") (EVar "run")) (EVar "claims")) (EFieldAccess (EVar "pass") "passState")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")))))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "state0"))))
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "passState" (TyCon "UnitState")) (field "passLeft" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "passWaiting" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "passMoved" (TyCon "Bool"))))) ())
(DTypeSig false "attempt" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Pass") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect ("IO") None (TyCon "Pass")))))))
(DFunDef false "attempt" ((PVar "run") (PVar "claims") (PVar "pass") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "pass") "passState")) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "other")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces")))) (EVar "others"))) (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))))) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple PWild PWild (PCon "None")) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))))) (arm (PTuple PWild PWild (PCon "Some" PWild)) ((GBool (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EVar "decls")))) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (EVar "mid")))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))))) (arm (PTuple PWild PWild (PCon "Some" (PVar "w"))) () (EMatch (EApp (EVar "makeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))) (fa "passWaiting" (EBinOp "::" (ETuple (EVar "mid") (EVar "w")) (EFieldAccess (EVar "pass") "passWaiting")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass")))) (arm (PCon "Ok" (PVar "ready")) () (EBlock (DoLet false false (PVar "after") (EApp (EVar "Ref") (EVar "ready"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (ELam ((PVar "lowered")) (EApp (EApp (EVar "$setRef") (EVar "after")) (EVar "lowered")))) (EVar "ready"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "after") "value") "stStored")) (arm (PCon "Some" (PVar "stored")) () (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (EVar "stored")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EFieldAccess (EVar "after") "value"))))))))))))))))))))
(DTypeSig false "awaitStored" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))))
(DFunDef false "awaitStored" ((PVar "run") (PVar "claims") (PVar "state") (PVar "waiting")) (ELetGroup ((lgb "poll" (clause ((PLit LUnit)) (EIf (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "mid") (PVar "weak"))) (EApp (EVar "isSome") (EApp (EApp (EVar "storedUnit") (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EApp (EVar "Some") (EVar "weak"))))))) (EVar "waiting")) (ELit LUnit) (EMatch (EApp (EVar "medakaUnitFailed") (ELit LUnit)) (arm (PLit (LInt 0)) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EVar "poll") (ELit LUnit))))) (arm (PLit (LInt 2)) () (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (arm PWild () (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed"))))))))) (EApp (EVar "poll") (ELit LUnit))))
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "message")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "message"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig false "missedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "missedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/heads.missed"))))
(DTypeSig false "againWithBodies" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againWithBodies" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitWarnedEnv"))) (ELit (LString "=1"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not hold the unit of ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on without its bodies; the program is emitted again with every body")))))
(DTypeSig true "againUnserved" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againUnserved" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the module store does not serve ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on as its heads; the program is emitted again with every body")))))
(DTypeSig false "againWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "againWith" ((PVar "env") (PVar "why")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "standsIn") (ELit LUnit))) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "ePutStrLn") (EVar "why")) (ELit LUnit))) (DoLet false false (PVar "again") (EApp (EApp (EVar "runCommand") (ELit (LString "/usr/bin/env"))) (EBinOp "++" (EVar "env") (EBinOp "::" (EApp (EVar "executablePath") (ELit LUnit)) (EApp (EVar "args") (ELit LUnit)))))) (DoExpr (EMatch (EVar "again") (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoExpr (EApp (EVar "putStr") (EVar "out"))) (DoExpr (EApp (EVar "stageExit") (EVar "code"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the emission could not be run again: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))))
(DTypeSig true "standsIn" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "standsIn" ((PLit LUnit)) (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (EVar "siblingTargetEnv"))) (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "siblingStandInsEnv"))) (ELit (LString "")))))
(DTypeSig false "headsEnv" (TyCon "String"))
(DFunDef false "headsEnv" () (ELit (LString "MEDAKA_UNIT_HEADS")))
(DTypeSig false "emitFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitFrom" ((PVar "run") PWild (PList) (PVar "state")) (EBlock (DoLet false false (PVar "listed") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EVar "reverse") (EFieldAccess (EVar "state") "stFiles"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/manifest")))) (EVar "listed")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "saveRecord") (EVar "run")) (EVar "state")))))))
(DFunDef false "emitFrom" ((PVar "run") (PVar "n") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple (PCon "Some" (PTuple (PVar "file") (PVar "handed"))) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ERecordUpdate (EVar "found") ((fa "stFiles" (EBinOp "::" (EVar "file") (EFieldAccess (EVar "found") "stFiles"))))))))) (arm PWild ((GBool (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EVar "decls")))) (EApp (EVar "againWithBodies") (EVar "mid"))) (arm PWild () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EApp (EVar "Some") (EVar "n"))) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EVar "ready")))))))))))
(DTypeSig false "visibleTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "visibleTo" ((PVar "run") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen")))) (EFieldAccess (EVar "run") "runUnits")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "other") (EVar "mid")) (EBinOp "/=" (EVar "other") (ELit (LString "core")))) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EFieldAccess (EVar "run") "runSorted"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "other") (ELit (LString "core"))) (EBinOp "/=" (EVar "mid") (ELit (LString "core")))))) (EFieldAccess (EVar "run") "runSorted")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "others"))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "==" (EVar "other") (EVar "mid")))) (EFieldAccess (EVar "run") "runSorted")))))))))
(DTypeSig false "readBack" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readBack" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readBack" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stOuts"))))) (EMatch (EApp (EApp (EVar "readStored") (EVar "store")) (EVar "key")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state")))))) (arm PWild () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig false "readFor" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState"))))))))
(DFunDef false "readFor" ((PVar "run") (PVar "mid") (PVar "visible") (PVar "state")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible")))) (EVar "state"))) (ELam ((PVar "ready")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (EVar "ready")))))
(DTypeSig false "readKept" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readKept" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readKept" ((PVar "run") (PCons (PVar "subject") (PVar "rest")) (PVar "state")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "subject")) (EFieldAccess (EVar "state") "stKept")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (EVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "subject")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) () (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": unreadable"))))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "keptOf") (EVar "text")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "kept")) () (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "stKept" (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "kept")) (EFieldAccess (EVar "state") "stKept"))))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "nothing holds what the unit of ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " keeps"))))))))
(DTypeSig false "withOut" (TyFun (TyCon "String") (TyFun (TyCon "UnitOut") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withOut" ((PVar "mid") (PVar "out") (PVar "state")) (EBlock (DoLet false false (PVar "facts") (EFieldAccess (EVar "state") "stFacts")) (DoExpr (ERecordUpdate (EVar "state") ((fa "stOuts" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "out")) (EFieldAccess (EVar "state") "stOuts"))) (fa "stFacts" (ERecordUpdate (EVar "facts") ((fa "pfBinders" (EApp (EApp (EVar "map") (EApp (EVar "addBinderRows") (EFieldAccess (EFieldAccess (EVar "out") "outRows") "urBinders"))) (EFieldAccess (EVar "facts") "pfBinders")))))))))))
(DTypeSig false "hiddenOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))
(DFunDef false "hiddenOf" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "names") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "clausesRefs") (EVar "clauses"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "forwards") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EVar "acc"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "acc")))))) (EVar "omEmpty")) (EVar "unfoldings"))) (DoLet false false (PVar "read") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EApp (EApp (EVar "filter") (EVar "isInterface")) (EVar "decls")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))))) (EVar "entries"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "ImplEntry" PWild PWild) () (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (arm (PCon "TopLevel" PWild) () (EListLit)))))) (EVar "unfoldings")))) (DoLet false false (PVar "told") (EApp (EApp (EApp (EVar "toldNames") (EVar "bodies")) (EVar "forwards")) (EVar "read"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "told"))))) (EVar "names"))) (EVar "omEmpty"))))))
(DTypeSig false "toldNames" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "toldNames" ((PVar "bodies") (PVar "forwards") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EVar "seen")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bodies"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "forwards")))) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))))) (EApp (EApp (EVar "go") (EVar "names")) (EVar "omEmpty"))))
(DTypeSig false "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "toldUnfolding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LinkedUnfolding") (TyCon "Bool"))))
(DFunDef false "toldUnfolding" ((PVar "hidden") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "hidden")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))
(DTypeSig false "seenFacts" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyCon "ProgramFacts")))))
(DFunDef false "seenFacts" ((PVar "run") (PVar "visible") (PVar "facts")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible"))) (EVar "omEmpty"))) (DoLet false false (PVar "units") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits"))) (EVar "omEmpty"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "pfExternSources" (EApp (EApp (EVar "map") (EApp (EVar "filter") (ELam ((PVar "source")) (ELet false PWild (EAnnot (EVar "source") (TyCon "ExternSource")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "units")))))))) (EFieldAccess (EVar "facts") "pfExternSources"))))))))
(DData Private "Lowering" () ((variant "Lowering" (ConNamed (field "lwText" (TyCon "String")) (field "lwTold" (TyCon "UnitFacts")) (field "lwRows" (TyCon "UnitRows")) (field "lwKept" (TyCon "Kept")) (field "lwFunctions" (TyApp (TyCon "List") (TyCon "String"))) (field "lwEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "lwNames" (TyApp (TyCon "List") (TyCon "String"))) (field "lwSymbols" (TyApp (TyCon "List") (TyCon "String"))) (field "lwBinders" (TyApp (TyCon "List") (TyCon "String"))) (field "lwTypes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "lowering" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit")))) (TyCon "Lowering"))))))))))
(DFunDef false "lowering" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported")) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "mergedUnitFacts") (EApp (EApp (EVar "map") (ELam ((PVar "out")) (ELet false PWild (EAnnot (EVar "out") (TyCon "UnitOut")) (EFieldAccess (EVar "out") "outFacts")))) (EVar "imported")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "unitDeclarations") (EVar "mid")) (EVar "visible"))) (DoLet false false (PVar "linked") (EApp (EVar "notingReads") (EApp (EApp (EVar "unitRows") (EVar "mid")) (EApp (EVar "rowsOver") (EVar "imported"))))) (DoLet false false (PTuple (PVar "lowered") (PVar "optimised") (PVar "initial")) (EApp (EApp (EApp (EApp (EVar "lowerUnit") (EVar "linked")) (EFieldAccess (EVar "run") "runConfig")) (EApp (EApp (EApp (EVar "seenFacts") (EVar "run")) (EVar "visible")) (EFieldAccess (EVar "state") "stFacts"))) (EVar "declarations"))) (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "contexts") (PVar "declFacts")) (EVar "lowered")) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))) (EVar "contexts")) (EVar "declFacts"))) (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PTuple (PVar "everyExposed") (PVar "exposedEntries")) (EApp (EApp (EApp (EVar "exposed") (EVar "run")) (EVar "declarations")) (EVar "optimised"))) (DoLet false false (PVar "everyUnfolding") (EApp (EApp (EVar "unfoldingRows") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "lowered"))) (DoLet false false (PVar "hidden") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hiddenOf") (EVar "run")) (EVar "mid")) (EVar "decls")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "everyExposed")))) (EVar "everyExposed")) (EVar "exposedEntries")) (EVar "everyUnfolding"))) (DoLet false false (PVar "exposedBinds") (EApp (EApp (EVar "filter") (ELam ((PVar "bind")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "bind"))) (EVar "hidden"))))) (EVar "everyExposed"))) (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "sited") (EVar "mid")) (EVar "exposedBinds")) (EVar "exposedEntries")) (EApp (EApp (EVar "filter") (EApp (EVar "toldUnfolding") (EVar "hidden"))) (EVar "everyUnfolding")))) (DoLet false false (PVar "input") (EApp (EApp (EApp (EApp (EApp (EVar "withUnit") (EVar "isEntry")) (EVar "foreign")) (EFieldAccess (EVar "handed") "sitedTables")) (EVar "hidden")) (EApp (EApp (EVar "withSelfChecks") (EVar "False")) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EVar "withProgramProfile") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runProfile") (EVar "None"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runRequirement") (EVar "RawUnchecked"))) (EFieldAccess (EVar "run") "runDomain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EFieldAccess (EVar "run") "runSource"))))))) (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "program"))) (DoLet false false (PVar "clash") (EApp (EVar "numTestClash") (EApp (EApp (EVar "map") (EVar "entryKey")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))))) (DoExpr (EMatch (ETuple (EVar "clash") (EApp (EApp (EVar "strangers") (EVar "run")) (EVar "plan"))) (arm (PTuple (PCon "Some" (PVar "instance")) PWild) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": the instance "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"))))))) (arm (PTuple PWild (PAs "names" (PCons PWild PWild))) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": no program-wide id for "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "emitUnit") (EVar "input")) (EVar "plan")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))))) (arm (PCon "Ok" (PVar "emitted")) () (EBlock (DoLet false false (PVar "ownPlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "lowered"))) (DoExpr (EMatch (EApp (EApp (EVar "planPackage") (EVar "ownPlan")) (EVar "lowered")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "described")) () (EBlock (DoLet false false (PTuple (PVar "functions") (PVar "entries")) (EApp (EVar "bodyReads") (EVar "linked"))) (DoLet false false (PTuple (PVar "readBinds") (PVar "readEntries")) (EApp (EVar "bodiesRead") (EVar "linked"))) (DoLet false false (PVar "binders") (EApp (EVar "bindersAsked") (EVar "linked"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Lowering" ((fa "lwText" (EFieldAccess (EVar "emitted") "emText")) (fa "lwTold" (EFieldAccess (EVar "emitted") "emTold")) (fa "lwKept" (ERecordCreate "Kept" ((fa "keptRows" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden"))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "keptFacts" (EFieldAccess (EVar "emitted") "emKept"))))) (fa "lwRows" (ERecordCreate "UnitRows" ((fa "urBindings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden")))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "urInstances" (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EVar "described") "instances")) (EFieldAccess (EVar "described") "methods"))) (fa "urUnfoldings" (EFieldAccess (EVar "handed") "sitedUnfoldings")) (fa "urBinds" (EFieldAccess (EVar "handed") "sitedBinds")) (fa "urEntries" (EFieldAccess (EVar "handed") "sitedEntries")) (fa "urBinders" (EApp (EApp (EVar "filterMap") (EApp (EVar "binderRowIn") (EFieldAccess (EFieldAccess (EVar "state") "stFacts") "pfBinders"))) (EApp (EApp (EVar "bodyBinderIds") (EVar "exposedBinds")) (EVar "exposedEntries"))))))) (fa "lwFunctions" (EVar "functions")) (fa "lwEntries" (EVar "entries")) (fa "lwNames" (EApp (EApp (EApp (EApp (EApp (EVar "namesRead") (EFieldAccess (EVar "linked") "linkedUnfoldings")) (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EVar "binders"))) (fa "lwSymbols" (EFieldAccess (EVar "emitted") "emDeclared")) (fa "lwBinders" (EVar "binders")) (fa "lwTypes" (EBinOp "++" (EApp (EApp (EApp (EVar "typesNamed") (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EFieldAccess (EVar "emitted") "emRosters")))))))))))))))))))
(DTypeSig false "namesRead" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "namesRead" ((PVar "unfoldings") (PVar "programs") (PVar "binds") (PVar "entries") (PVar "binders")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CMethod" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CDict" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple PWild (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "forwarded") (EVar "unfoldings")) (EVar "seen"))) (DoExpr (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "isOwnedName") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))) (EApp (EVar "hashKeys") (EVar "seen")))))))
(DTypeSig false "forwarded" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forwarded" ((PVar "unfoldings") (PVar "seen")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "added") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "count") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBlock (DoLet false false (PVar "target") (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EVar "name")) (arm (PCon "ImplEntry" (PVar "method") PWild) () (EVar "method")))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "target")) (EVar "seen"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "head")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "head")) (EVar "seen"))) (EVar "inner") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "head")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EBinOp "+" (EVar "inner") (ELit (LInt 1)))))))) (EVar "count")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EVar "count"))))))) (ELit (LInt 0))) (EVar "unfoldings"))) (DoExpr (EIf (EBinOp ">" (EVar "added") (ELit (LInt 0))) (EApp (EVar "go") (ELit LUnit)) (ELit LUnit))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "readsOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readsOf" ((PVar "run") (PVar "mid") (PVar "made") (PVar "mentioned")) (EBlock (DoLet false false (PVar "tokens") (EApp (EApp (EVar "writtenIn") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "capital") (EVar "name"))))) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EFieldAccess (EVar "token") "tkText")))) (EVar "tokens")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "functionRead")) (EFieldAccess (EVar "made") "lwFunctions")) (EApp (EApp (EVar "map") (EVar "entryRead")) (EFieldAccess (EVar "made") "lwEntries"))) (EApp (EApp (EVar "map") (EVar "rowRead")) (EFieldAccess (EVar "made") "lwNames"))) (EApp (EApp (EVar "map") (EVar "symbolRead")) (EFieldAccess (EVar "made") "lwSymbols"))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "signatureRead")) (EBinOp "++" (EVar "written") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "made") "lwNames")))) (EApp (EApp (EVar "map") (EVar "typeRead")) (EApp (EVar "typesRead") (EVar "tokens")))) (EApp (EApp (EVar "map") (EVar "heldRead")) (EFieldAccess (EVar "made") "lwTypes"))) (EVar "mentioned"))) (EVar "omEmpty")))) (EApp (EApp (EVar "map") (EVar "headRead")) (EFieldAccess (EVar "made") "lwBinders"))) (EApp (EApp (EVar "map") (EVar "keptRead")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy"))))))))
(DTypeSig false "writtenIn" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "writtenIn" ((PVar "run") (PVar "mid")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storePaths")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "identifierTokens") (EVar "text"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "typesRead" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesRead" ((PVar "tokens")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EListLit (EVar "name") (EApp (EVar "bareName") (EVar "name"))))) (EApp (EVar "typesWritten") (EVar "tokens"))))
(DTypeSig false "typesWritten" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesWritten" ((PVar "tokens")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "capital") (EFieldAccess (EVar "token") "tkText")) (EFieldAccess (EVar "token") "tkAfterDot")) (EFieldAccess (EVar "token") "tkInBrace")) (EApp (EVar "Some") (EFieldAccess (EVar "token") "tkText")) (EVar "None"))))) (EVar "tokens")))
(DTypeSig false "capital" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "capital" ((PVar "name")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
(DTypeSig false "namedTypes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "namedTypes" ((PVar "mid") (PVar "named") (PVar "visible")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EBinOp "==" (EVar "other") (ELit (LString "core")))) (ETuple (EVar "other") (EVar "decls")) (ETuple (EVar "other") (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EMatch (EApp (EVar "typeAloneNames") (EVar "decl")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "named")))) (EVar "names"))) (arm (PCon "None") () (EVar "True"))))) (EVar "decls")))))) (EVar "visible")))
(DTypeSig false "readAlone" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "UnitOut")) (TyCon "UnitOut"))))))
(DFunDef false "readAlone" ((PVar "names") (PVar "symbols") (PVar "binders") (PTuple (PVar "owner") (PVar "out"))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "owner"))) (DoLet false false (PVar "read") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "names"))))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "read") (EFieldAccess (EVar "row") "lbName"))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "head")) (EApp (EApp (EVar "omHasKey") (EVar "head")) (EVar "binders")))) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "read") (EVar "name"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))))) (EFieldAccess (EVar "rows") "urUnfoldings")))))) (fa "outFacts" (EApp (EApp (EApp (EApp (EVar "unitFactsAmong") (EVar "owned")) (EVar "names")) (EVar "symbols")) (EFieldAccess (EVar "out") "outFacts"))))))))
(DTypeSig false "readCheck" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "UnitOut"))) (TyFun (TyCon "Lowering") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "readCheck" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported") (PVar "made")) (EIf (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_READ_CHECK"))) (EApp (EVar "Some") (ELit (LString "1")))) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "readAlone") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwNames")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwSymbols")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwBinders")) (EVar "omEmpty")))) (EVar "imported"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwTypes")) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EApp (EApp (EApp (EVar "namedTypes") (EVar "mid")) (EVar "named")) (EVar "visible"))) (EVar "state")) (EVar "alone")) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (ELit (LString "it does not lower against what it read by name alone")))) (arm (PCon "Ok" (PVar "again")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "again") "lwText") (EFieldAccess (EVar "made") "lwText")) (EApp (EVar "Err") (ELit (LString "its IR is another against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "again") "lwRows"))) (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "made") "lwRows")))) (EApp (EVar "Err") (ELit (LString "its rows are others against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "again") "lwTold")) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "made") "lwTold"))) (EApp (EVar "Err") (ELit (LString "its facts are others against what it read by name alone"))) (EApp (EVar "Ok") (ELit LUnit)))))))))))
(DTypeSig false "typesNamed" (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typesNamed" ((PVar "programs") (PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "name") (ELam ((PVar "n")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "/=" (EVar "n") (ELit (LString ""))) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "seen")) (ELit LUnit))))) (DoLet false false (PVar "record") (ELam ((PVar "n") (PVar "fields")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EApp (EVar "each") (EVar "name")) (EVar "fields")) (EApp (EVar "name") (EVar "n")))))) (DoLet false false (PVar "ofPat") (EApp (EVar "patNamed") (EVar "name"))) (DoLet false false (PVar "ofGuard") (ELam ((PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBind" (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CGBool" PWild) () (ELit LUnit))))) (DoLet false false (PVar "ofArm") (ELam ((PVar "arm")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofGuard")) (EVar "guards"))))) (arm (PCon "CArmAlt" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofGuard")) (EVar "guards")))))))) (DoLet false false (PVar "labels") (ELam ((PVar "fields")) (EApp (EApp (EVar "map") (ELam ((PCon "CField" (PVar "f") PWild PWild)) (EVar "f"))) (EVar "fields")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "n") PWild) () (EIf (EApp (EVar "capital") (EApp (EVar "bareName") (EVar "n"))) (EApp (EVar "name") (EVar "n")) (ELit LUnit))) (arm (PCon "CRecord" (PVar "n") (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CFieldAccess" PWild (PVar "f") (PVar "n") PWild) () (EApp (EApp (EVar "record") (EVar "n")) (EListLit (EVar "f")))) (arm (PCon "CRecordUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CVariantUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CLam" (PVar "pats") PWild) () (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats"))) (arm (PCon "CLet" PWild (PVar "p") PWild PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CMatch" PWild (PVar "arms")) () (EApp (EApp (EVar "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CDecision" PWild (PVar "arms") PWild) () (EApp (EApp (EVar "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CLetGroup" (PVar "group") PWild) () (EApp (EApp (EVar "each") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats")))) (EVar "clauses")))) (EVar "group"))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EVar "each") (ELam ((PVar "stmt")) (EMatch (EVar "stmt") (arm (PCon "CSLet" PWild (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm PWild () (ELit LUnit))))) (EVar "stmts"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EVar "hashKeys") (EVar "seen")))))
(DTypeSig false "patNamed" (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EVar "name") (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "b")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps")))) (EApp (EApp (EVar "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EVar "name") (EVar "n"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "RecPatField" (PVar "f") PWild PWild (PVar "sub"))) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EVar "name") (EVar "f")) (ELit LUnit))) (DoExpr (EMatch (EVar "sub") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p"))) (arm (PCon "None") () (ELit LUnit))))))) (EVar "fields")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit LUnit))
(DTypeSig false "lowerOne" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "lowerOne" ((PVar "run") (PVar "number") (PTuple (PVar "mid") (PVar "decls")) (PVar "visible") (PVar "weak") (PVar "next") (PVar "state")) (EBlock (DoLet false false (PVar "privy") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "other") PWild)) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stOuts")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "other")))) (EVar "privy")) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stKept")) (EVar "None"))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "Some" (PVar "kept"))) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EApp (EApp (EVar "withKept") (EVar "kept")) (EVar "out"))))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "None")) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EVar "out")))) (arm PWild () (EListLit))))) (EVar "visible"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "imported"))) (arm (PCon "Err" (PVar "refused")) () (EApp (EVar "refused") (ELit LUnit))) (arm (PCon "Ok" (PVar "made")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readCheck") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EVar "imported")) (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "made") "lwRows")) (DoLet false false (PVar "told") (EFieldAccess (EVar "made") "lwTold")) (DoLet false false (PTuple (PVar "signed") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EApp (EApp (EVar "toldDecls") (EVar "run")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "readsOf") (EVar "run")) (EVar "mid")) (EVar "made")) (EVar "mentioned"))) (DoLet false false (PVar "answer") (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (DoLet false false (PVar "key") (EMatch (EVar "weak") (arm (PCon "Some" (PVar "w")) ((GBool (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "strongKey") (EVar "w")) (EVar "reads")) (EVar "answer")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "isStored") (EBinOp "||" (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "isRoundTrip") (ELit LUnit)))) (DoLet false false (PVar "rowsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EVar "rows"))) (ELit (LString "")))) (DoLet false false (PVar "factsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EVar "told")) (ELit (LString "")))) (DoLet false false (PVar "kept") (EIf (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "keptText") (EFieldAccess (EVar "made") "lwKept")) (ELit (LString "")))) (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "mid"))) (DoLet false false (PVar "handed") (ERecordCreate "Handed" ((fa "handedDigest" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "restDigest") (EVar "run")) (EVar "mid")) (EVar "decls")) (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EApp (EApp (EVar "restRows") (EVar "owned")) (EVar "rows")))) (ELit (LString "")))) (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EApp (EApp (EVar "restOfUnitFacts") (EVar "owned")) (EVar "told"))) (ELit (LString "")))) (EVar "observed")) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "read")))) (ELit (LString ""))))) (EVar "mentioned"))) (EVar "headless"))) (fa "handedBodies" (EIf (EApp (EVar "isSome") (EVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "bodyDigests") (EVar "rows")) (EApp (EApp (EApp (EVar "namedItems") (EVar "owned")) (EVar "rows")) (EVar "told"))) (EApp (EApp (EVar "headItems") (EVar "mid")) (EVar "rows"))) (EVar "signed")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EListLit (ETuple (EApp (EVar "keptRead") (EVar "mid")) (EApp (EApp (EApp (EVar "keptDigest") (EVar "mid")) (EVar "decls")) (EVar "kept")))))) (EListLit)))))) (DoLet false false (PVar "files") (EIf (EVar "isEntry") (EBlock (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "made") "lwText"))) (DoExpr (EApp (EVar "Ok") (ETuple (EListLit) (EVar "False"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "written") (EVar "run")) (EVar "mid")) (EVar "number")) (EVar "key")) (EVar "weak")) (EListLit (EFieldAccess (EVar "made") "lwText") (EVar "rowsText") (EVar "factsText") (EApp (EVar "handedText") (EVar "handed")) (EApp (EVar "joinNl") (EVar "reads")) (EVar "kept"))))) (DoExpr (EMatch (EVar "files") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "isKept"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "handedOn") (EVar "rows")) (EVar "told")) (EVar "rowsText")) (EVar "factsText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "out")) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state"))) (DoLet false false (PVar "held") (EMatch (EVar "key") (arm (PCon "Some" (PVar "k")) ((GBool (EVar "isKept"))) (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "after"))) (arm PWild () (EVar "after")))) (DoExpr (EApp (EVar "next") (ERecordUpdate (EVar "held") ((fa "stKept" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "run") "runSubjects")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "made") "lwKept")) (EFieldAccess (EVar "held") "stKept")) (EFieldAccess (EVar "held") "stKept"))) (fa "stFiles" (EBinOp "++" (EVar "file") (EFieldAccess (EVar "held") "stFiles"))) (fa "stEntry" (EIf (EVar "isEntry") (EFieldAccess (EVar "made") "lwText") (EFieldAccess (EVar "held") "stEntry"))) (fa "stEntryReads" (EIf (EVar "isEntry") (EVar "reads") (EFieldAccess (EVar "held") "stEntryReads")))))))))))))))))))))
(DTypeSig false "written" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))))))
(DFunDef false "written" ((PVar "run") (PVar "mid") (PVar "number") (PVar "key") (PVar "weak") (PVar "texts")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key") (EVar "weak") (EVar "texts")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k")) (PCon "Some" (PVar "w")) (PList (PVar "text") (PVar "rowsText") (PVar "factsText") (PVar "handedText") (PVar "readsText") (PVar "kept"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rowsPath") (PVar "factsPath") (PVar "ifacePath")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoLet false false (PVar "earlier") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "listed")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "fileLines") (EVar "listed")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoLet false false (PVar "kept") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "ll") (EVar "text")) (ETuple (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")) (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "text")) (ELit (LString "\n")))) (ETuple (EVar "rowsPath") (EApp (EVar "sealed") (EVar "rowsText"))) (ETuple (EVar "factsPath") (EApp (EVar "sealed") (EVar "factsText"))) (ETuple (EVar "ifacePath") (EApp (EVar "sealed") (EVar "handedText"))) (ETuple (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "readsText"))) (ETuple (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "kept"))) (ETuple (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EVar "k") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "candidateLimit") (ELit (LInt 1)))) (EVar "earlier")))) (ELit (LString "\n"))))))) (DoExpr (EMatch (ETuple (EVar "kept") (EVar "number")) (arm (PTuple (PCon "Ok" PWild) PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "ll")) (EVar "True")))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "None")) () (EApp (EVar "Err") (EVar "why"))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "Some" (PVar "n"))) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not take ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EVar "n")) (EVar "text"))))))))) (arm (PTuple PWild PWild PWild (PCons (PVar "text") PWild)) () (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "number"))) (EVar "text"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "not written: no text"))))))
(DTypeSig false "besideManifest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "besideManifest" ((PVar "run") (PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/u"))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "n")))) (ELit (LString ".ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "text")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "file")) (EVar "False")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not written: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "reason")))) (ELit (LString "")))))))))
(DTypeSig false "isRoundTrip" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRoundTrip" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_ROUNDTRIP"))) (EApp (EVar "Some") (ELit (LString "1")))))
(DTypeSig false "handedOn" (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))))
(DFunDef false "handedOn" ((PVar "rows") (PVar "told") (PVar "rowsText") (PVar "factsText")) (EIf (EApp (EVar "isRoundTrip") (ELit LUnit)) (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "back")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "back"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "rows do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "facts do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "told")))))))
(DTypeSig false "strangers" (TyFun (TyCon "UnitRun") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "strangers" ((PVar "run") (PVar "plan")) (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "planned")) () (EBlock (DoLet false false (PVar "found") (EAnnot (EVar "planned") (TyCon "IdentityPlan"))) (DoLet false false (PVar "known") (EFieldAccess (EVar "run") "runIdentity")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "types")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "types"))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "files")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "files")))) (EListLit) (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "types"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "types"))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "files"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "files"))))))))))
(DData Private "UnitRecord" () ((variant "UnitRecord" (ConNamed (field "recMid" (TyCon "String")) (field "recSource" (TyCon "String")) (field "recKey" (TyCon "String")) (field "recIface" (TyCon "String")) (field "recImports" (TyCon "String")) (field "recSees" (TyCon "String")) (field "recSurface" (TyCon "String"))))) ())
(DData Private "ProgramRecord" () ((variant "ProgramRecord" (ConNamed (field "prTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "prFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prUnits" (TyApp (TyCon "List") (TyCon "UnitRecord"))) (field "prEntry" (TyCon "String")) (field "prEntrySource" (TyCon "String")) (field "prEntryIr" (TyCon "String")) (field "prEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "recordMagic" (TyCon "String"))
(DFunDef false "recordMagic" () (ELit (LString "mdk-prog-7")))
(DTypeSig false "recordFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "recordFiles" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig false "lastPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".mids"))))))
(DTypeSig false "baseFiles" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "baseFiles" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (ELit (LString "base")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig false "recordMids" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recordMids" ((PVar "record")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits")) (EListLit (EFieldAccess (EVar "record") "prEntry"))))
(DTypeSig false "writeBase" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeBase" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "record") (PVar "entryIr")) (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record")))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "llPath") (EVar "entryIr")) (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body")))))))))))
(DTypeSig false "recordAt" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))
(DFunDef false "recordAt" ((PTuple (PVar "recPath") (PVar "llPath")) (PVar "files")) (EMatch (ETuple (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (EApp (EVar "readFile") (EVar "llPath"))) (arm (PTuple (PCon "Some" (PVar "record")) (PCon "Ok" (PVar "entryText"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "record") "prFiles") (EVar "files")))) (EApp (EVar "Some") (ETuple (EVar "record") (EVar "entryText")))) (arm PWild () (EVar "None"))))
(DTypeSig false "baseRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))))
(DFunDef false "baseRecord" ((PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false false (PVar "handed") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))) (EVar "files")))) (DoExpr (EMatch (EVar "handed") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) ((GBool (EApp (EApp (EApp (EVar "wholePair") (EVar "mids")) (EVar "record")) (EVar "entryText")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: this tree has no record of an emission, and plans from the one handed to it")))) (DoExpr (EVar "handed")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "handedRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))
(DFunDef false "handedRecord" ((PVar "store") (PVar "keyConfig")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false true (PVar "named") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "decodeRecord"))) (ELam ((PVar "record")) (ELet false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EApp (EVar "unconfined") (EVar "keyConfig"))) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record"))) (EIf (EBinOp "==" (EVar "recPath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EApp (EVar "Some") (EVar "record")) (EVar "None"))))))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "findMap") (EVar "named")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".rec")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "toOption") (EApp (EVar "listDir") (EVar "dir"))))))))))
(DTypeSig false "wholePair" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wholePair" ((PVar "mids") (PVar "record") (PVar "entryText")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "recordMids") (EVar "record")) (EVar "mids")) (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr"))))
(DTypeSig false "surfaceDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "surfaceDigest" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EVar "brought")) (EVar "among")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoExpr (EApp (EVar "sha256Hex") (EFieldAccess (EVar "parts") "opRest")))))
(DTypeSig false "importsDigest" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "importsDigest" ((PVar "decls")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "useModuleIds") (EVar "decls")))))
(DTypeSig false "seesDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "seesDigest" ((PVar "closures") (PVar "mid")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))))))
(DTypeSig false "encodeRecord" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "encodeRecord" ((PVar "record")) (EBlock (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EListLit (EVar "recordMagic"))) (EListLit (EListLit (ELit (LString "E")) (EFieldAccess (EVar "record") "prEntry") (EFieldAccess (EVar "record") "prEntrySource") (EFieldAccess (EVar "record") "prEntryIr")))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EListLit (ELit (LString "T")) (EVar "name")))) (EFieldAccess (EVar "record") "prTypes"))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EListLit (ELit (LString "R")) (EVar "name")))) (EFieldAccess (EVar "record") "prEntryReads"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EListLit (ELit (LString "F")) (EVar "mid") (EVar "file")))) (EFieldAccess (EVar "record") "prFiles"))) (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EListLit (ELit (LString "U")) (EFieldAccess (EVar "u") "recMid") (EFieldAccess (EVar "u") "recSource") (EFieldAccess (EVar "u") "recKey") (EFieldAccess (EVar "u") "recIface") (EFieldAccess (EVar "u") "recImports") (EFieldAccess (EVar "u") "recSees") (EFieldAccess (EVar "u") "recSurface")))) (EFieldAccess (EVar "record") "prUnits")))) (DoExpr (EIf (EApp (EApp (EVar "all") (EApp (EVar "all") (EVar "plainField"))) (EVar "rows")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EVar "join") (ELit (LString "\t")))) (EVar "rows"))) (ELit (LString "\n")))) (EVar "None")))))
(DTypeSig false "plainField" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainField" ((PVar "field")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\t"))) (EVar "field"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "field")))))
(DTypeSig false "decodeRecord" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))
(DFunDef false "decodeRecord" ((PVar "text")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "split") (ELit (LString "\t")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text")))) (arm (PCons (PList (PVar "magic")) (PCons (PList (PLit (LString "E")) (PVar "entry") (PVar "source") (PVar "ir")) (PVar "rest"))) ((GBool (EBinOp "==" (EVar "magic") (EVar "recordMagic")))) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "T")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "F")) (PVar "mid") (PVar "file")) () (EListLit (ETuple (EVar "mid") (EVar "file")))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "reads") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "R")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "units") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "U")) (PVar "mid") (PVar "src") (PVar "key") (PVar "iface") (PVar "imports") (PVar "sees") (PVar "surface")) () (EListLit (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "src")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees")) (fa "recSurface" (EVar "surface")))))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "length") (EVar "types")) (EApp (EVar "length") (EVar "files"))) (EApp (EVar "length") (EVar "reads"))) (EApp (EVar "length") (EVar "units"))) (EApp (EVar "length") (EVar "rest"))) (EApp (EVar "Some") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EVar "types")) (fa "prFiles" (EVar "files")) (fa "prUnits" (EVar "units")) (fa "prEntry" (EVar "entry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EVar "ir")) (fa "prEntryReads" (EVar "reads"))))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "saveRecord" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "saveRecord" ((PVar "run") (PVar "state")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EFieldAccess (EVar "run") "runUnits"))) (DoLet false false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runFileList")) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits")))) (DoLet false false (PVar "last") (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recMid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recSource"))) (ELit (LString "")))) (EFieldAccess (EVar "u") "recSurface")) (EVar "acc"))))) (EVar "omEmpty")) (EBinOp "++" (EApp (EApp (EVar "lastSurfaces") (EVar "store")) (EVar "run")) (EVar "last")))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "decls")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unitRecordOf") (EVar "run")) (EVar "store")) (EVar "state")) (EVar "known")) (EVar "parsed")) (EVar "sees"))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "movedSince") (EVar "last")) (EVar "rows")) (arm (PCon "Some" (PVar "said")) () (EApp (EVar "ePutStrLn") (EVar "said"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "state") "stEntry") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "length") (EVar "rows")) (EApp (EVar "length") (EVar "others")))))) (EBlock (DoLet false false (PVar "record") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames")) (fa "prFiles" (EFieldAccess (EVar "run") "runFileList")) (fa "prUnits" (EVar "rows")) (fa "prEntry" (EFieldAccess (EVar "run") "runEntry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EApp (EVar "sha256Hex") (EFieldAccess (EVar "state") "stEntry"))) (fa "prEntryReads" (EFieldAccess (EVar "state") "stEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EVar "record")) (EApp (EVar "Some") (EFieldAccess (EVar "state") "stEntry")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EVar "record")) (EFieldAccess (EVar "state") "stEntry"))))) (arm PWild () (ELit LUnit))))))))
(DTypeSig false "movedSince" (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "movedSince" ((PVar "last") (PVar "rows")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "last"))) (DoLet false false (PVar "differing") (ELam ((PVar "pick")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "before")) (arm (PCon "Some" (PVar "was")) ((GBool (EBinOp "/=" (EApp (EVar "pick") (EVar "was")) (EApp (EVar "pick") (EVar "u"))))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid"))) (arm PWild () (EVar "None")))))) (EVar "rows")))) (DoLet false false (PVar "keys") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recKey"))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "keys")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "keys"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "rows"))))) (ELit (LString " have another key than at the last emission; another source: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recSource"))))))) (ELit (LString "; another interface digest: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recIface"))))))) (ELit (LString ""))))))))
(DTypeSig false "someOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "someOf" ((PVar "names")) (EIf (EApp (EVar "isEmpty") (EVar "names")) (ELit (LString "none")) (EIf (EBinOp "<=" (EApp (EVar "length") (EVar "names")) (ELit (LInt 8))) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 8))) (EVar "names"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EBinOp "-" (EApp (EVar "length") (EVar "names")) (ELit (LInt 8)))))) (ELit (LString " more"))))))
(DTypeSig false "unitRecordOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "UnitRecord"))))))))))
(DFunDef false "unitRecordOf" ((PVar "run") (PVar "store") (PVar "state") (PVar "known") (PVar "parsed") (PVar "sees") (PTuple (PVar "mid") (PVar "decls"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stIfaces"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key")) (PCon "Some" (PVar "iface"))) () (EApp (EVar "Some") (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EVar "decls")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))))) (fa "recSees" (EApp (EApp (EVar "seesDigest") (EVar "sees")) (EVar "mid"))) (fa "recSurface" (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "")))) (EVar "known")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))) (arm (PTuple (PCon "Some" (PVar "surface")) PWild) () (EVar "surface")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "written"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EVar "written"))))) (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EFieldAccess (EVar "run") "runBroughtParsed")) (EVar "omEmpty")) (EVar "mid")) (EVar "written"))) (arm PWild () (ELit (LString ""))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "writeRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "record") (PVar "entryIr")) (EBlock (DoLet false false (PVar "mids") (EApp (EVar "recordMids") (EVar "record"))) (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EFieldAccess (EVar "record") "prFiles")) (EVar "mids"))) (DoExpr (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EBinOp "++" (EMatch (EVar "entryIr") (arm (PCon "Some" (PVar "text")) () (EListLit (ETuple (EVar "llPath") (EVar "text")))) (arm (PCon "None") () (EListLit))) (EListLit (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EBinOp "++" (EApp (EVar "joinNl") (EVar "mids")) (ELit (LString "\n")))) (ETuple (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prEntry")) (EApp (EVar "sealed") (EVar "body"))))))))))))
(DTypeSig false "lastRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "sharedRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "sharedRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "entry")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (ELit (LString "any tree")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "entry"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "lastRecordOf" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "lastRecordOf" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "decodeRecord") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "entry")))) (EVar "decodeRecord")))))
(DTypeSig false "lastSurfaces" (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitRun") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "UnitRecord"))))))
(DFunDef false "lastSurfaces" ((PVar "store") (PVar "run")) (EMatch (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runEntry")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "forecastRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "forecastRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EApp (EVar "lastRecordOf") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (EApp (EApp (EVar "handedRecord") (EVar "store")) (EVar "keyConfig"))))
(DTypeSig true "bodiesWanted" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))))
(DFunDef false "bodiesWanted" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (ELet false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PTuple (PVar "mid") PWild PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString "")))) (ELet false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (ELam ((PVar "record")) (EApp (EApp (EApp (EApp (EVar "bodiesAgainst") (EVar "store")) (EVar "record")) (EApp (EApp (EVar "omFromPairs") (EVar "files")) (EVar "omEmpty"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods")))))))))))
(DTypeSig false "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresInterface") (EVar "inner")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "bodiesAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))
(DFunDef false "bodiesAgainst" ((PVar "store") (PVar "record") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "filed") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "record") "prFiles")) (EVar "omEmpty"))) (DoLet false false (PVar "recorded") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false true (PVar "held") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "u")) () (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "filed")))) (EApp (EVar "fileExists") (EVar "ll")))))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EVar "held") (EVar "mid"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "units"))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sees")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (EVar "declaresInterface")) (EVar "decls")) (EApp (EApp (EVar "any") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EVar "moved"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "held") (ELit (LString "core"))) (EBinOp "<=" (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "omSize") (EVar "wanted"))) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "length") (EVar "units"))))) (EApp (EVar "Some") (EVar "wanted")) (EVar "None")))))
(DData Abstract "PartPlan" () ((variant "PartPlan" (ConNamed (field "ppStore" (TyCon "UnitStore")) (field "ppRecord" (TyCon "ProgramRecord")) (field "ppEntryText" (TyCon "String")) (field "ppKeyConfig" (TyCon "KeyConfig")) (field "ppSource" (TyCon "String")) (field "ppChanged" (TyApp (TyCon "List") (TyCon "String"))) (field "ppLinks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "ppSees" (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))) ())
(DTypeSig true "nothingChanged" (TyFun (TyCon "PartPlan") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "plan")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "plan") "ppChanged")))
(DTypeSig false "partLimit" (TyCon "Int"))
(DFunDef false "partLimit" () (ELit (LInt 6)))
(DTypeSig false "partWidest" (TyCon "Int"))
(DFunDef false "partWidest" () (ELit (LInt 16)))
(DTypeSig false "partRounds" (TyCon "Int"))
(DFunDef false "partRounds" () (ELit (LInt 3)))
(DTypeSig false "askedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "askedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.asked"))))
(DTypeSig false "whyPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "whyPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.why"))))
(DTypeSig false "saidPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "saidPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.said"))))
(DTypeSig false "gaveUp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "gaveUp" ((PVar "dir") (PVar "why")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "partWithout" (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "partWithout" ((PVar "plan") (PVar "mods")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0")))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "lowered")) (EApp (EApp (EVar "any") (EVar "declaresInterface")) (EVar "decls"))) (EVar "None") (EApp (EVar "Some") (EVar "mid"))))) (EVar "mods"))) (EVar "omEmpty"))))))
(DTypeSig false "unservedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unservedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.unserved"))))
(DTypeSig true "partUnserved" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "partUnserved" ((PVar "dir") (PVar "mid")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (EVar "mid")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "wholeSaid" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "wholeSaid" ((PVar "why")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the whole program is emitted: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))
(DTypeSig true "partPlanOf" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "partPlanOf" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_PART"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (EApp (EApp (EApp (EApp (EApp (EVar "planIn") (EVar "store")) (EApp (EVar "configOf") (EVar "config"))) (EVar "srcName")) (EVar "files")) (EVar "mods"))))))
(DTypeSig false "planIn" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "planIn" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mods")) (EBlock (DoLet false false (PVar "mids") (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "files")) (EVar "mids"))) (EVar "files")) (arm (PCon "Some" (PVar "own")) () (EApp (EVar "Some") (EVar "own"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "baseRecord") (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planAgainst") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "mods")) (EVar "mids")) (EVar "record")) (EVar "entryText"))) (arm (PCon "None") () (EBlock (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "wholeSaid") (EApp (EApp (EVar "otherModules") (EApp (EVar "fileLines") (EVar "text"))) (EVar "mids")))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "otherModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "otherModules" ((PVar "last") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromNames") (EVar "last")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromNames") (EVar "now")) (EVar "omEmpty"))) (DoLet false false (PVar "new") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "before"))))) (EVar "now"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "after"))))) (EVar "last"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "new")) (EApp (EVar "isEmpty") (EVar "gone"))) (EIf (EBinOp "==" (EVar "last") (EVar "now")) (ELit (LString "the record of the last emission cannot be read, or is of other files")) (ELit (LString "its modules are not in the order of the last emission"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "its modules are not those of the last emission; new: ")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "new")))) (ELit (LString "; gone: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "gone")))) (ELit (LString "")))))))
(DTypeSig false "planAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))))
(DFunDef false "planAgainst" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "mods") (PVar "mids") (PVar "record") (PVar "entryText")) (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromNames") (EVar "mids")) (EVar "omEmpty"))) (DoLet false false (PVar "brought") (EApp (EVar "broughtNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods")))) (DoLet false false (PVar "sameSurface") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed"))) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (EBinOp "&&" (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "u") "recMid")) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EVar "brought")) (EVar "among")) (EVar "mid")) (EVar "decls")) (EFieldAccess (EVar "u") "recSurface"))))) (EVar "mods")))))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") PWild (PVar "decls"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "decls")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))) (DoLet false false (PVar "relinked") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "&&" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "/=" (EApp (EApp (EVar "map") (EVar "importsDigest")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written"))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recImports"))))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "closures") (EIf (EApp (EVar "isEmpty") (EVar "relinked")) (EVar "omEmpty") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods"))))) (DoLet false false (PVar "seeingMore") (EIf (EApp (EVar "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "==" (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recSees"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits")))) (DoLet false false (PVar "unmet") (EIf (EBinOp "/=" (EBinOp "++" (EVar "recorded") (EListLit (EFieldAccess (EVar "record") "prEntry"))) (EVar "mids")) (EApp (EVar "Some") (ELit (LString "its modules are not those of the last emission"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "record") "prEntry")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "record") "prEntrySource"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "record") "prEntry"))) (ELit (LString " changed")))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "core"))))) (EVar "changed")) (EApp (EVar "Some") (ELit (LString "the prelude changed"))) (EIf (EBinOp ">" (EApp (EVar "length") (EVar "changed")) (EVar "partLimit")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "changed"))))) (ELit (LString " modules changed, and a part starts from at most "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "partLimit")))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "sameSurface")) (EFieldAccess (EVar "record") "prUnits"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "sameSurface") (EVar "u"))))) (EFieldAccess (EVar "record") "prUnits")))))) (ELit (LString " changed in more than function bodies, signatures and constructors")))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "seeingMore"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EVar "relinked"))))) (ELit (LString " imports other modules, and "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "seeingMore")))) (ELit (LString " see other modules for it")))) (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr")) (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EApp (EVar "fileExists") (EVar "ll"))))))) (EVar "kept")))) (EApp (EVar "Some") (ELit (LString "the store no longer holds every unit of the last emission"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "unmet") (arm (PCon "Some" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "None")))) (arm (PCon "None") () (EApp (EVar "Some") (ERecordCreate "PartPlan" ((fa "ppStore" (EVar "store")) (fa "ppRecord" (EVar "record")) (fa "ppEntryText" (EVar "entryText")) (fa "ppKeyConfig" (EVar "keyConfig")) (fa "ppSource" (EVar "srcName")) (fa "ppChanged" (EVar "changed")) (fa "ppLinks" (EIf (EApp (EVar "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "u") "recMid") (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written")))) (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")))) (EVar "None"))))) (EFieldAccess (EVar "record") "prUnits")))) (fa "ppSees" (ELam (PWild) (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods")))))))))))))
(DTypeSig true "partEntryText" (TyFun (TyCon "PartPlan") (TyCon "String")))
(DFunDef false "partEntryText" ((PVar "plan")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " as Part"))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "n")))) (ELit (LString ""))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "plan") "ppChanged")))) (ELit (LString "\n\nmain = ()\n"))))
(DTypeSig true "emitRecorded" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitRecorded" ((PVar "dir") (PVar "plan")) (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EVar "dir")) (EVar "plan")) (EVar "omEmpty")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: no module changed since the last emission")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EVar "dir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppRecord")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "plan") "ppEntryText")))))))
(DTypeSig false "writePartManifest" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "writePartManifest" ((PVar "dir") (PVar "plan") (PVar "keys")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EFieldAccess (EVar "plan") "ppStore")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "u") "recKey")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "keys"))))) (DoExpr (EVar "ll")))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/manifest")))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "listed")) (ELit (LString "\n")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "reason")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "typeModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeModule" ((PVar "word")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "word")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "word"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "emitPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "emitPart" ((PVar "dir") (PVar "plan") (PVar "config") (PVar "domain") (PVar "facts") (PVar "sources") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "srcName") (EFieldAccess (EVar "plan") "ppSource")) (DoLet false false (PVar "part") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons PWild (PVar "others")) () (EApp (EVar "reverse") (EVar "others"))) (arm (PList) () (EListLit)))) (DoLet false false (PVar "asPlanned") (EApp (EApp (EVar "all") (ELam ((PVar "mid")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")))) (EBinOp "==" (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EVar "files")) (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EFieldAccess (EVar "record") "prFiles")))))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoLet false false (PVar "keptNames") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "typeModule") (EVar "name"))) (EVar "changed"))))) (EFieldAccess (EVar "record") "prTypes"))) (DoLet false false (PVar "typeNames") (EBinOp "++" (EVar "keptNames") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "changed")) (EVar "decls") (EListLit)))) (EVar "part"))))) (EVar "omEmpty"))))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "record") "prFiles"))) (DoLet false false (PVar "planned") (EMatch (ETuple (EApp (EApp (EVar "planNamedIdentity") (EFieldAccess (EVar "record") "prTypes")) (EVar "files")) (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EVar "files"))) (arm (PTuple (PCon "Some" (PVar "before")) (PCon "Some" (PVar "now"))) ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "before") "types")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "now") "types"))))) (EVar "keptNames")))) (EApp (EVar "Some") (EVar "now"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "planned") (arm (PCon "None") ((GBool (EVar "asPlanned"))) (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "the types of the changed modules move the id of a type another module declares")))) (arm (PCon "Some" (PVar "identity")) ((GBool (EVar "asPlanned"))) (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "part"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "part")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "RawUnchecked")) (fa "runProfile" (EVar "None")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "part")) (fa "runEntry" (ELit (LString ""))) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "part"))) (fa "runStore" (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppStore"))) (fa "runKeyConfig" (EFieldAccess (EVar "plan") "ppKeyConfig")) (fa "runFiles" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "file"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "file")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "record") "prFiles"))) (fa "runBodyLimit" (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EFieldAccess (EVar "record") "prFiles")) (fa "runParsed" (EListLit)) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "part"))) (fa "runBroughtParsed" (EVar "omEmpty"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "start") (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stKept" (EVar "omEmpty")) (fa "stStored" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recKey")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stIfaces" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recIface")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stBodies" (EVar "omEmpty")) (fa "stShared" (EVar "omEmpty")) (fa "stBodyUnits" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit)) (fa "stEntry" (ELit (LString ""))) (fa "stEntryReads" (EFieldAccess (EVar "record") "prEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partFrom") (EVar "run")) (EVar "plan")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "run") "runSorted"))) (EVar "start"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "a changed module is not the one the part was planned from"))))))))
(DTypeSig true "loadedDigests" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "loadedDigests" ((PVar "prelude") (PVar "mods")) (EMatch (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods")) (arm (PCon "Some" (PVar "store")) () (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "None") () (EVar "omEmpty"))))
(DTypeSig true "attemptPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyFun (TyCon "PartPlan") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Bool"))))))
(DFunDef false "attemptPart" ((PVar "dir") (PVar "plan") (PVar "attempt")) (ELetGroup ((lgb "go" (clause ((PVar "rounds") (PVar "current")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (ELit (LString ""))))) (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitTryTo") (EApp (EVar "saidPath") (EVar "dir")))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "attempt") (EVar "current"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (DoExpr (EVar "False"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "pid") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "medakaUnitTried") (EVar "pid")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EVar "saidPath") (EVar "dir"))))))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "partSaid") (EVar "plan")) (EVar "current")))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "current") "ppEntryText"))) (DoExpr (EVar "True"))) (EIf (EBinOp "<=" (EVar "pid") (ELit (LInt 0))) (EVar "False") (EMatch (EApp (EVar "readFile") (EApp (EVar "unservedPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "mid")) ((GBool (EBinOp "/=" (EVar "mid") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EVar "againUnserved") (EVar "mid"))) (DoExpr (EVar "False")))) (arm PWild () (EApp (EApp (EVar "widened") (EVar "rounds")) (EVar "current"))))))))))) (lgb "widened" (clause ((PVar "rounds") (PVar "current")) (EMatch (EApp (EApp (EVar "joining") (EVar "current")) (EApp (EVar "askedPath") (EVar "dir"))) (arm (PCon "Ok" (PCon "Some" (PVar "wider"))) ((GBool (EBinOp ">" (EVar "rounds") (ELit (LInt 1))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "wider"))) (arm (PCon "Ok" (PCon "Some" PWild)) () (EApp (EVar "whole") (EBinOp "++" (EBinOp "++" (ELit (LString "units still read what moved after ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "partRounds")))) (ELit (LString " attempts"))))) (arm (PCon "Ok" (PCon "None")) () (EMatch (EApp (EVar "readFile") (EApp (EVar "whyPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "why")) ((GBool (EBinOp "/=" (EVar "why") (ELit (LString ""))))) (EApp (EVar "whole") (EVar "why"))) (arm PWild () (EVar "False")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "whole") (EVar "why")))))) (lgb "whole" (clause ((PVar "why")) (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "False")))))) (EApp (EApp (EVar "go") (EVar "partRounds")) (EVar "plan"))))
(DTypeSig false "joining" (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PartPlan")))))))
(DFunDef false "joining" ((PVar "plan") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (EVar "omEmpty"))) (DoLet false false (PVar "asked") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "fileLines") (EVar "text")))) (EVar "omEmpty"))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "recorded")))) (EVar "asked"))) (EApp (EVar "Err") (ELit (LString "a unit that read what moved is not in the record"))) (EIf (EBinOp ">" (EBinOp "+" (EApp (EVar "length") (EFieldAccess (EVar "plan") "ppChanged")) (EApp (EVar "length") (EVar "asked"))) (EVar "partWidest")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "asked"))))) (ELit (LString " more units read what moved ("))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "asked")))) (ELit (LString "), and a part holds at most "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "partWidest")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordUpdate (EVar "plan") ((fa "ppChanged" (EBinOp "++" (EFieldAccess (EVar "plan") "ppChanged") (EVar "asked"))))))))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig false "partSaid" (TyFun (TyCon "PartPlan") (TyFun (TyCon "PartPlan") (TyCon "String"))))
(DFunDef false "partSaid" ((PVar "plan") (PVar "lowered")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EFieldAccess (EVar "lowered") "ppChanged")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission, and no other unit is lowered again")))) (arm (PVar "readers") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "readers")))) (ELit (LString " read what moved and are lowered again, and no other unit is"))))))))
(DTypeSig false "partFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "partFrom" ((PVar "run") (PVar "plan") (PVar "pending") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state") (PVar "asked")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")))) (EFieldAccess (EVar "plan") "ppChanged"))) (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (ELit (LString "a unit of the part took no key"))) (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EApp (EApp (EApp (EVar "finishPart") (EVar "run")) (EVar "plan")) (EVar "state")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EFieldAccess (EVar "run") "runDir"))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "asked")) (ELit (LString "\n")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (clause ((PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state0") (PVar "asked")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "==" (EFieldAccess (EVar "u") "recMid") (EVar "mid"))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits")) (arm (PCon "Some" (PVar "recorded")) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible")))) (EVar "state0"))) (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoLet false false (PVar "next") (ELam ((PVar "after")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stIfaces")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stStored"))) (arm (PTuple (PCon "Some" (PVar "digest")) (PCon "Some" (PVar "now"))) ((GBool (EBinOp "==" (EVar "digest") (EFieldAccess (EVar "recorded") "recIface")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "run")) (EVar "plan")) (EVar "mid")) (EFieldAccess (EVar "recorded") "recKey")) (EVar "now")) (arm (PCon "Ok" (PVar "readers")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "after")) (EBinOp "++" (EVar "readers") (EVar "asked")))) (arm (PCon "Err" (PVar "why")) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " tells otherwise"))))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " hands every unit that sees it something else")))))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (EApp (EVar "next") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))) (arm (PTuple PWild PWild (PCon "Some" PWild)) () (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "the store does not hold what ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " sees"))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EVar "next")) (EVar "ready"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is lowered under no key"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is no unit of the last emission"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pending")) (EVar "start")) (EListLit))))
(DTypeSig false "readersOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "readersOf" ((PVar "run") (PVar "plan") (PVar "mid") (PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "was") (EVar "now")))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "before")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "was"))) (DoLet false false (PTuple PWild PWild PWild (PVar "after")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "now"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "before")) (EApp (EVar "readSealed") (EVar "after"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "movedBodies") (EFieldAccess (EApp (EVar "handedOf") (EVar "a")) "handedBodies")) (EFieldAccess (EApp (EVar "handedOf") (EVar "b")) "handedBodies"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "moved")) (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntryReads")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntry"))) (ELit (LString " read what")))) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")) (EVar "None") (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EApp (EVar "fileLines") (EVar "text")))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EListLit)) (EBlock (DoLet false false (PVar "sees") (EApp (EFieldAccess (EVar "plan") "ppSees") (ELit LUnit))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "filter") (ELam ((PVar "reader")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "reader")) (EVar "sees")))))) (EVar "asked"))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the store does not hold what")))))))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "there is no store to say what"))))))
(DTypeSig false "movedBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "movedBodies" ((PVar "was") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromPairs") (EVar "was")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromPairs") (EVar "now")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "before")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after"))))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "was")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "now"))))) (EVar "omEmpty")))))
(DTypeSig false "finishPart" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "finishPart" ((PVar "run") (PVar "plan") (PVar "state")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "units") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "mid") PWild PWild)) (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppLinks")) (arm (PCon "Some" (PTuple PWild (PVar "imports") (PVar "sees"))) () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees"))))) (arm (PCon "None") () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key"))))))) (arm PWild () (EVar "u")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EFieldAccess (EVar "run") "runDir")) (EVar "plan")) (EFieldAccess (EVar "state") "stStored")) (arm (PCon "Err" PWild) () (EApp (EVar "stageExit") (ELit (LInt 1)))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "now") (ERecordUpdate (EVar "record") ((fa "prUnits" (EVar "units")) (fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppSource")) (EVar "now")) (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppEntryText")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EVar "now")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "clausesRefs" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "PackageIdentity" false) (mem "planNamedIdentity" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackagePlan" false) (mem "planPackage" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitWarnedEnv" false) (mem "siblingStandInsEnv" false) (mem "siblingTargetEnv" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "SiblingPair" false) (mem "bareDecl" false) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "ObservedParts" false) (mem "TypedPart" false) (mem "broughtNames" false) (mem "observedDecls" false) (mem "observedParts" false) (mem "typeAloneNames" false) (mem "typeName" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "bindersAsked" false) (mem "bodiesRead" false) (mem "bodyReads" false) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "exposeBodies" false) (mem "LinkedBinding" true) (mem "LinkedRows" true) (mem "LinkedUnfolding" true) (mem "linkedRowsOf" false) (mem "notingReads" false) (mem "siteRef" false) (mem "siteRefOf" false) (mem "UnfoldTarget" true) (mem "unitRows" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerUnit" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false) (mem "unfoldingRows" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Reader" false) (mem "Writer" false) (mem "decodeStream" false) (mem "encodeStream" false) (mem "rStr" false) (mem "wStr" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "foldExpr" false) (mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false) (mem "renumberUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "mergedUnitFacts" false) (mem "decodeUnitFacts" false) (mem "encodeUnitFacts" false) (mem "namedUnitFacts" false) (mem "restOfUnitFacts" false) (mem "unitFactsAmong" false) (mem "unitImplHeads" false))))
(DUse false (UseGroup ("backend" "llvm_emit_units") ((mem "emitUnit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "keys" false "hashKeys"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "range" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false) (mem "identifierTokens" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "addBinderRows" false) (mem "binderRowIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DTypeSig false "unitDeclarations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "unitDeclarations" ((PVar "mid") (PVar "units")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "==" (EVar "other") (EVar "mid")) (EVar "decls") (EApp (EApp (EMethodRef "filter") (EVar "bodiless")) (EVar "decls"))))) (EVar "units")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bodiless" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bodiless") (EVar "inner")))
(DFunDef false "bodiless" ((PRec "DData" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "bodiless" (PWild) (EVar "False"))
(DTypeSig false "importClosures" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "importClosures" ((PVar "entry") (PVar "units")) (EBlock (DoLet false false (PVar "every") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "every") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "set") (PVar "dep")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "acc")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "more"))) (EVar "set"))) (arm (PCon "None") () (EVar "set"))))) (EApp (EApp (EVar "omFromNames") (EListLit (EVar "mid") (ELit (LString "core")))) (EVar "omEmpty"))) (EApp (EVar "useModuleIds") (EVar "decls"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "seen")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units")))))
(DData Private "UnitOut" () ((variant "UnitOut" (ConNamed (field "outRows" (TyCon "UnitRows")) (field "outFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig false "rowsOver" (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyCon "LinkedRows")))
(DFunDef false "rowsOver" ((PVar "outs")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EFieldAccess (EAnnot (EVar "out") (TyCon "UnitOut")) "outRows"))) (EVar "outs"))) (DoExpr (EApp (EApp (EApp (EVar "exposeBodies") (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBindings"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urInstances"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urUnfoldings"))) (EVar "rows")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBinds"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urEntries"))) (EVar "rows"))))))
(DTypeSig false "planBindings" (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "LinkedBinding"))))
(DFunDef false "planBindings" ((PVar "described")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EVar "described") "bindings")))
(DTypeSig false "exposed" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "exposed" ((PVar "run") (PVar "declarations") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "omEmpty"))) (DoLet false false (PVar "within") (ELam ((PVar "nodes")) (EMatch (EFieldAccess (EVar "run") "runBodyLimit") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "limit")) () (EBinOp "<=" (EVar "nodes") (EVar "limit")))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PAs "clauses" (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild)) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "kept"))) (EApp (EVar "within") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))))) (arm PWild () (EVar "False"))))) (EVar "binds")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body")))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body"))))))) (EVar "impls")))))))
(DData Private "Sited" () ((variant "Sited" (ConNamed (field "sitedBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "sitedEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "sitedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "sitedTables" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))))))) ())
(DTypeSig false "sited" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyCon "Sited")))))))
(DFunDef false "sited" ((PVar "mid") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "binds")) (fa "sitedEntries" (EVar "entries")) (fa "sitedUnfoldings" (EVar "unfoldings")) (fa "sitedTables" (EListLit)))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "tables") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "at") (ELam ((PVar "table")) (EApp (EApp (EApp (EVar "siteIn") (EVar "known")) (EVar "tables")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "")))))) (DoLet false false (PVar "sitedBinds") (EApp (EApp (EMethodRef "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EVar "mapBindLocs") (EApp (EVar "at") (EVar "name"))) (EVar "b")))) (EVar "binds"))) (DoLet false false (PVar "sitedEntries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString ""))))) (EVar "entry")))) (EVar "entries"))) (DoLet false false (PVar "sitedUnfoldings") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EVar "name"))) (EVar "row"))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (EVar "row")))))) (EVar "unfoldings"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "tables"))) (DoExpr (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "sitedBinds")) (fa "sitedEntries" (EVar "sitedEntries")) (fa "sitedUnfoldings" (EVar "sitedUnfoldings")) (fa "sitedTables" (EApp (EApp (EMethodRef "map") (ELam ((PVar "table")) (ETuple (EVar "table") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EVar "held"))))))) (EApp (EVar "omKeys") (EVar "held"))))))))))
(DTypeSig false "siteIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))))
(DFunDef false "siteIn" ((PVar "known") (PVar "tables") (PVar "table") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "siteRefOf") (EVar "loc"))) (EVar "loc") (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (EVar "noDeclLoc") (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "known")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "siteRef") (EVar "table")) (EMethodRef "index"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EUnOp "!" (EVar "tables"))))) (DoLet false false (PVar "index") (EApp (EVar "listLen") (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EMethodRef "index")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tables")) (EApp (EApp (EApp (EVar "omInsert") (EVar "table")) (EBinOp "::" (EVar "loc") (EVar "sites"))) (EUnOp "!" (EVar "tables"))))) (DoExpr (EApp (EApp (EVar "siteRef") (EVar "table")) (EMethodRef "index")))))))))))
(DTypeSig false "freshened" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "freshened" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "BinderId" (PVar "m") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (EVar "acc") (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EVar "freshBinderId") (EVar "m"))) (EVar "acc"))))) (EVar "BM.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EVar "optionOr") (EVar "bid")) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table"))))))) (EVar "rows")))))
(DTypeSig false "canonical" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "canonical" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PTuple (PVar "table") PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "acc") (PVar "next")) (PCon "BinderId" PWild (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (ETuple (EVar "acc") (EVar "next")) (ETuple (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "next")) (EVar "acc")) (EBinOp "+" (EVar "next") (ELit (LInt 1))))))) (ETuple (EVar "BM.empty") (ELit (LInt 0)))) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" (PVar "m") (PVar "n")) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EVar "BinderId") (EVar "m")) (EVar "ordinal"))) (arm (PCon "None") () (EVar "bid"))))))) (EVar "rows")))))
(DTypeSig false "exposedBodyLimit" (TyCon "Int"))
(DFunDef false "exposedBodyLimit" () (EVar "inlineBudget"))
(DTypeSig false "bodyLimitOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "bodyLimitOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "stringToInt") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "exposedBodyLimit")))))
(DData Public "UnitStore" () ((variant "UnitStore" (ConNamed (field "storeDir" (TyCon "String")) (field "storeCompiler" (TyCon "String")) (field "storeSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "storePaths" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "unitStoreEnv" (TyCon "String"))
(DFunDef false "unitStoreEnv" () (ELit (LString "MEDAKA_UNIT_STORE")))
(DTypeSig true "unitStoreOfEnv" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "UnitStore"))))))
(DFunDef false "unitStoreOfEnv" ((PVar "prelude") (PVar "mods")) (EBlock (DoLet false false (PVar "compiler") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_COMPILER"))) (arm (PCon "Some" (PVar "named")) ((GBool (EBinOp "/=" (EVar "named") (ELit (LString ""))))) (EVar "named")) (arm PWild () (EApp (EVar "buildFingerprint") (ELit LUnit))))) (DoExpr (EMatch (ETuple (EApp (EVar "getEnv") (EVar "unitStoreEnv")) (EVar "prelude")) (arm (PTuple (PCon "Some" (PVar "dir")) (PCon "Some" (PVar "texts"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "/=" (EVar "compiler") (ELit (LString "")))))) (EBlock (DoLet false false (PTuple (PVar "runtimeText") (PVar "coreText")) (EVar "texts")) (DoLet false false (PVar "scratch") (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (EVar "siblingTargetEnv"))) (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "siblingStandInsEnv"))) (ELit (LString "")))) (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PTuple PWild (PVar "entry") PWild) PWild) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "dirname") (EVar "entry")) (ELit (LString "/"))))) (arm (PList) () (EVar "None"))) (EVar "None"))) (DoLet false false (PVar "isKept") (ELam ((PVar "path")) (EMatch (EVar "scratch") (arm (PCon "Some" (PVar "under")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "under")) (EVar "path")))) (arm (PCon "None") () (EVar "True"))))) (DoExpr (EApp (EVar "Some") (ERecordCreate "UnitStore" ((fa "storeDir" (EVar "dir")) (fa "storeCompiler" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "compiler"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "externsDigest") (EVar "runtimeText")))) (ELit (LString "")))) (fa "storeSources" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "path") PWild)) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "isKept") (EVar "path")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "text"))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "core"))) (EApp (EVar "sha256Hex") (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "runtimeText")) (EApp (EVar "sha256Hex") (EVar "coreText"))))) (EVar "omEmpty"))) (EVar "mods"))) (fa "storePaths" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "path") PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "path")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "externsDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "externsDigest" ((PVar "runtimeText")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "l"))))) (EApp (EVar "fileLines") (EVar "runtimeText"))))))
(DTypeSig false "weakKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "weakKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "decls")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))))) (DoLet false false (PVar "seen") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "other")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces"))))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "==" (EApp (EMethodRef "length") (EVar "seen")) (EApp (EMethodRef "length") (EVar "others"))))) (EApp (EVar "Some") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "mdk-unit-12")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EFieldAccess (EVar "run") "runKeyConfig") "kcUnit") (EVar "mid") (EVar "source")) (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls"))) (EVar "seen")))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "strongKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "strongKey" ((PVar "weak") (PVar "reads") (PVar "answer")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "::" (EVar "weak") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "name")))) (ELit (LString ""))))) (EVar "reads"))))))
(DTypeSig false "answerTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "answerTo" ((PVar "run") (PVar "state") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (ELam ((PVar "name")) (EIf (EApp (EVar "isShared") (EVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stShared")) (arm (PCon "Some" (PVar "owners")) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "owner") PWild)) (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EApp (EVar "BM.entries") (EVar "owners")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "found")) (ELit (LString "-")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EVar "found"))))))) (arm (PCon "None") () (ELit (LString "-")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stBodies")) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "digest"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EVar "digest")) (arm PWild () (ELit (LString "-")))))))))
(DTypeSig false "functionRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "functionRead" ((PVar "name")) (EBinOp "++" (ELit (LString "b:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "entryRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "entryRead" ((PVar "key")) (EBinOp "++" (ELit (LString "e:")) (EApp (EVar "plainName") (EVar "key"))))
(DTypeSig false "rowRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowRead" ((PVar "name")) (EBinOp "++" (EIf (EApp (EVar "isCopyName") (EVar "name")) (ELit (LString "c:")) (ELit (LString "r:"))) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "symbolRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "symbolRead" ((PVar "symbol")) (EBinOp "++" (ELit (LString "s:")) (EApp (EVar "plainName") (EVar "symbol"))))
(DTypeSig false "signatureRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "signatureRead" ((PVar "name")) (EBinOp "++" (ELit (LString "t:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "typeRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeRead" ((PVar "name")) (EBinOp "++" (ELit (LString "d:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "heldRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "heldRead" ((PVar "name")) (EBinOp "++" (ELit (LString "k:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig false "headRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headRead" ((PVar "head")) (EBinOp "++" (ELit (LString "h:")) (EApp (EVar "plainName") (EVar "head"))))
(DTypeSig false "keptRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keptRead" ((PVar "mid")) (EBinOp "++" (ELit (LString "w:")) (EApp (EVar "plainName") (EVar "mid"))))
(DTypeSig false "isShared" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isShared" ((PVar "read")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "s:"))) (EVar "read")) (EApp (EApp (EVar "startsWith") (ELit (LString "t:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "d:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "k:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "h:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "c:"))) (EVar "read"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "text")) (EIf (EApp (EVar "plainField") (EVar "text")) (EVar "text") (EBinOp "++" (ELit (LString "#")) (EApp (EVar "sha256Hex") (EVar "text")))))
(DTypeSig false "candidatesPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "candidatesPath" ((PVar "store") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".keys"))))
(DTypeSig false "candidateLimit" (TyCon "Int"))
(DFunDef false "candidateLimit" () (ELit (LInt 8)))
(DTypeSig false "sealed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sealed" ((PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EVar "text")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))
(DTypeSig false "readSealed" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readSealed" ((PVar "path")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "splitOnce") (ELit (LString "\n")))) (EApp (EVar "readFile") (EVar "path"))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "digest") (PVar "text")))) ((GBool (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "text")) (EVar "digest")))) (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EVar "None"))))
(DTypeSig false "irDigestPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "irDigestPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".sum"))))
(DTypeSig false "readsPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "readsPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".reads"))))
(DTypeSig false "knowsBodies" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "knowsBodies" ((PVar "run") (PVar "state") (PVar "mid")) (EApp (EApp (EDictApp "all") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures"))))))
(DTypeSig false "heldKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "heldKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EDictApp "find") (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "fileLines") (EVar "text")))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isHeld" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "isHeld" ((PVar "store") (PVar "weak") (PVar "answer") (PVar "candidate")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "candidate"))) (arm (PCon "Some" (PVar "reads")) () (EBinOp "==" (EApp (EApp (EApp (EVar "strongKey") (EVar "weak")) (EApp (EVar "fileLines") (EVar "reads"))) (EVar "answer")) (EVar "candidate"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "claimedKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "claimedKey" ((PVar "run") (PVar "claims") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm (PCon "None") () (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (arm (PCon "Ok" (PVar "key")) ((GBool (EApp (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (EVar "key")))) (EApp (EVar "Some") (EVar "key"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "claimKeyPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "claimKeyPath" ((PVar "claims") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".key"))))
(DTypeSig false "fileLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "text")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text"))))
(DTypeSig false "restDigest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "String"))))))))))
(DFunDef false "restDigest" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "rowsText") (PVar "factsText") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "identityRowsBut") (EVar "headless")) (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls")) (EListLit (EApp (EVar "sha256Hex") (EVar "rowsText")) (EApp (EVar "sha256Hex") (EVar "factsText")) (EApp (EVar "sha256Hex") (EVar "observed")))) (EVar "mentioned")))))
(DData Private "Handed" () ((variant "Handed" (ConNamed (field "handedDigest" (TyCon "String")) (field "handedBodies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig false "handedText" (TyFun (TyCon "Handed") (TyCon "String")))
(DFunDef false "handedText" ((PVar "handed")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EFieldAccess (EVar "handed") "handedDigest") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EFieldAccess (EVar "handed") "handedBodies")))) (ELit (LString "\n"))))
(DTypeSig false "handedOf" (TyFun (TyCon "String") (TyCon "Handed")))
(DFunDef false "handedOf" ((PVar "text")) (EMatch (EApp (EVar "fileLines") (EVar "text")) (arm (PCons (PVar "digest") (PVar "rest")) () (ERecordCreate "Handed" ((fa "handedDigest" (EVar "digest")) (fa "handedBodies" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "name") (PVar "body")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "body")))) (arm PWild () (EVar "None"))))) (EVar "rest")))))) (arm (PList) () (ERecordCreate "Handed" ((fa "handedDigest" (ELit (LString ""))) (fa "handedBodies" (EListLit)))))))
(DTypeSig false "bodilessRows" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "bodilessRows" ((PVar "rows")) (ERecordUpdate (EVar "rows") ((fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DTypeSig false "noRows" (TyCon "UnitRows"))
(DFunDef false "noRows" () (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DTypeSig false "ownedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ownedBy" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "encodePair") (EVar "mid")) (ELit (LString "")))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "name")))))))
(DTypeSig false "toldByName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "toldByName" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownedBy") (EVar "mid"))) (DoExpr (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "own") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))))))
(DTypeSig false "isCopyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCopyName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "$"))) (EVar "name")) (EApp (EVar "not") (EApp (EVar "isOwnedName") (EVar "name")))))
(DTypeSig false "isOwnedName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOwnedName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EApp (EApp (EVar "contains") (ELit (LString "__"))) (EVar "name"))))
(DTypeSig false "bareName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "__"))) (EVar "name")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (arm (PCon "None") () (EVar "name"))) (EVar "name")))
(DTypeSig false "restRows" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyCon "UnitRows"))))
(DFunDef false "restRows" ((PVar "owned") (PVar "rows")) (EBlock (DoLet false false (PVar "bodiless") (EApp (EVar "bodilessRows") (EVar "rows"))) (DoExpr (ERecordUpdate (EVar "bodiless") ((fa "urBindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EVar "owned") (EVar "name")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True")))))) (EFieldAccess (EVar "rows") "urUnfoldings"))))))))
(DTypeSig false "namedItems" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "namedItems" ((PVar "owned") (PVar "rows") (PVar "told")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EIf (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "lbName")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "lbName")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBindings"))) (DoLet false false (PVar "unfoldings") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) ((GBool (EApp (EVar "owned") (EVar "name")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoLet false false (PTuple (PVar "named") (PVar "symbols")) (EApp (EApp (EVar "namedUnitFacts") (EVar "owned")) (EVar "told"))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "omFromPairs") (EVar "named")) (EVar "omEmpty"))) (DoLet false false (PVar "names") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "omKeys") (EVar "bindings")) (EApp (EVar "omKeys") (EVar "unfoldings"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "named")))) (EVar "omEmpty")))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "rowRead") (EVar "name")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bindings")))) (fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "unfoldings"))))))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "facts"))))))))) (EVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "symbol") (PVar "text"))) (ETuple (EApp (EVar "symbolRead") (EVar "symbol")) (EApp (EVar "sha256Hex") (EVar "text"))))) (EVar "symbols"))))))
(DTypeSig false "headItems" (TyFun (TyCon "String") (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "headItems" ((PVar "mid") (PVar "rows")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EBlock (DoLet false false (PVar "byHead") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "head")) (EApp (EApp (EApp (EVar "omInsert") (EVar "head")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "inner"))) (EListLit (EVar "row")))) (EVar "inner")))) (EVar "acc")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding"))))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "head")) (ETuple (EApp (EVar "headRead") (EVar "head")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "byHead"))))))))))) (EApp (EVar "omKeys") (EVar "byHead")))))))
(DTypeSig false "toldDecls" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "toldDecls" ((PVar "run") (PVar "mid") (PVar "decls0")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls0"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ETuple (EListLit) (EApp (EApp (EApp (EVar "observedDecls") (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (EListLit) (EVar "omEmpty")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EFieldAccess (EVar "run") "runBrought")) (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "decl")) (EMatch (ETuple (EApp (EVar "typeName") (EVar "decl")) (EApp (EVar "buildCtorToType") (EListLit (EVar "decl")))) (arm (PTuple (PCon "Some" (PVar "name")) (PCons (PTuple PWild (PVar "word")) PWild)) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "word")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EVar "decls"))) (DoLet false false (PVar "wordOf") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "part") "tpType")) (EVar "words")))))) (DoLet false false (PVar "typed") (ELam ((PVar "shown")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EBlock (DoLet false false (PVar "digest") (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "part") "tpText") (EApp (EMethodRef "debug") (EApp (EApp (EVar "omLookup") (EApp (EVar "wordOf") (EVar "part"))) (EFieldAccess (EFieldAccess (EVar "run") "runIdentity") "types")))))) (EApp (EVar "sha256Hex") (EFieldAccess (EVar "part") "tpText")))) (DoLet false false (PVar "names") (EIf (EApp (EVar "not") (EVar "shown")) (EFieldAccess (EVar "part") "tpNames") (EIf (EFieldAccess (EVar "part") "tpShown") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "part") "tpNames")) (EListLit)))) (DoLet false false (PVar "named") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "shown") (EFieldAccess (EVar "part") "tpHeadless")) (EFieldAccess (EVar "part") "tpExported")) (EListLit (EApp (EVar "bareName") (EFieldAccess (EVar "part") "tpType"))) (EListLit))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EVar "digest")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "named") (EVar "names"))) (EVar "omEmpty"))))))))) (EFieldAccess (EVar "parts") "opTyped")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EVar "signatureRead") (EApp (EVar "bareName") (EVar "name"))) (EApp (EVar "sha256Hex") (EVar "text"))))) (EFieldAccess (EVar "parts") "opSigned")) (EApp (EApp (EVar "toldUnder") (EVar "typeRead")) (EApp (EVar "typed") (EVar "True")))) (EApp (EApp (EVar "toldUnder") (EVar "heldRead")) (EApp (EVar "typed") (EVar "False")))) (EFieldAccess (EVar "parts") "opRest") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "signatureRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opMentions"))) (EVar "omEmpty")))) (EApp (EApp (EMethodRef "map") (EVar "typeRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opWords"))) (EVar "omEmpty"))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "Some") (EApp (EVar "wordOf") (EVar "part"))) (EVar "None"))))) (EFieldAccess (EVar "parts") "opTyped"))) (EVar "omEmpty")))))))))
(DTypeSig false "toldUnder" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "toldUnder" ((PVar "read") (PVar "items")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "items"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "read") (EVar "name")) (EMatch (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName"))) (arm (PList (PVar "one")) () (EVar "one")) (arm (PVar "several") () (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "reverse") (EVar "several"))))))))) (EApp (EVar "omKeys") (EVar "byName"))))))
(DTypeSig false "bodyDigests" (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "bodyDigests" ((PVar "rows")) (EBlock (DoLet false false (PVar "byOrdinal") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EMatch (EFieldAccess (EVar "row") "brId") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EVar "acc"))))))) (EVar "BM.empty")) (EFieldAccess (EVar "rows") "urBinders"))) (DoLet false true (PVar "digest") (ELam ((PVar "binds")) (ELam ((PVar "entries")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EVar "binds")) (fa "urEntries" (EVar "entries")) (fa "urBinders" (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "BinderId" PWild (PVar "n"))) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "byOrdinal")))) (EApp (EApp (EVar "bodyBinderIds") (EVar "binds")) (EVar "entries")))))))))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "bind")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "bind"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "bind")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBinds"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryArityKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (EListLit (EVar "ent")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urEntries"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "functionRead") (EVar "name")) (EApp (EApp (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "named")))) (EListLit))))) (EApp (EVar "omKeys") (EVar "named"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EApp (EVar "entryRead") (EVar "key")) (EApp (EApp (EVar "digest") (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups"))))))) (EApp (EVar "omKeys") (EVar "groups")))))))
(DTypeSig false "identityRows" (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "identityRows" () (EApp (EVar "identityRowsBut") (EVar "omEmpty")))
(DTypeSig false "identityRowsBut" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "identityRowsBut" ((PVar "left") (PVar "identity") (PVar "files") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "numbered") (ELam ((PVar "table") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "types"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "left"))))) (EApp (EVar "sort") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EVar "decls")))) (EVar "omEmpty")))))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (arm (PCon "Some" (PVar "file")) () (EListLit (EApp (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "files")) (EVar "file")))) (arm (PCon "None") () (EListLit)))))))
(DData Private "KeyConfig" () ((variant "KeyConfig" (ConNamed (field "kcUnit" (TyCon "String")) (field "kcProgram" (TyCon "String"))))) ())
(DTypeSig false "keyConfigOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "KeyConfig"))))
(DFunDef false "keyConfigOf" ((PVar "unit") (PVar "confine")) (ERecordCreate "KeyConfig" ((fa "kcUnit" (EVar "unit")) (fa "kcProgram" (EApp (EVar "joinNl") (EListLit (EVar "unit") (EVar "confine")))))))
(DTypeSig false "unconfined" (TyFun (TyCon "KeyConfig") (TyCon "KeyConfig")))
(DFunDef false "unconfined" ((PVar "keyConfig")) (EApp (EApp (EVar "keyConfigOf") (EFieldAccess (EVar "keyConfig") "kcUnit")) (ELit (LString ""))))
(DTypeSig false "configOf" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "KeyConfig"))))
(DFunDef false "configOf" ((PVar "config")) (EApp (EApp (EVar "keyConfigOf") (EApp (EVar "configText") (EVar "config"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "confineEmitEnv")))))
(DTypeSig false "configText" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "configText" ((PVar "config")) (EApp (EVar "joinNl") (EListLit (EApp (EMethodRef "debug") (EFieldAccess (EVar "config") "interpreted")) (EApp (EMethodRef "debug") (EFieldAccess (EVar "config") "jitted")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "noInline")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "config") "dumpAfter") (EListLit (ELit (LString "region sites")))) (EFieldAccess (EVar "config") "regionFunctions"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "targetProfileEnv"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMISSION_DESTINATION")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_MATRIX_DIR")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_VICTIM")))))))
(DTypeSig false "storedFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "storedFiles" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".ll"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".rows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".facts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".iface")))))))
(DTypeSig false "keptPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".kept"))))
(DTypeSig false "storedUnit" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Handed")))))))
(DFunDef false "storedUnit" ((PVar "run") (PVar "key")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rows") (PVar "facts") (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "fileExists") (EVar "ll")) (EApp (EVar "fileExists") (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")))) (EApp (EVar "fileExists") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "rows")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "facts")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "ll") (EApp (EVar "handedOf") (EVar "text"))))) (EApp (EVar "readSealed") (EVar "iface"))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "readStored" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))
(DFunDef false "readStored" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PTuple PWild (PVar "rowsPath") (PVar "factsPath") PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "rowsPath")) (EApp (EVar "readSealed") (EVar "factsPath"))) (arm (PTuple (PCon "Some" (PVar "rowsText")) (PCon "Some" (PVar "factsText"))) () (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "rows")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "factsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": unreadable")))))))))
(DData Private "Kept" () ((variant "Kept" (ConNamed (field "keptRows" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "keptFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig false "keptText" (TyFun (TyCon "Kept") (TyCon "String")))
(DFunDef false "keptText" ((PVar "kept")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkkept1"))) (EApp (EApp (EVar "wKept") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EFieldAccess (EVar "kept") "keptRows")))))) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "kept") "keptFacts")))))
(DTypeSig false "wKept" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "wKept" ((PVar "rowsText") (PVar "factsText") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "rowsText"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "factsText")))))
(DTypeSig false "rKept" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "rKept" ((PVar "r")) (EBlock (DoLet false false (PVar "rowsText") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "factsText") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (ETuple (EVar "rowsText") (EVar "factsText")))))
(DTypeSig false "keptOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Kept"))))
(DFunDef false "keptOf" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkkept1"))) (EVar "rKept")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rowsText") (PVar "factsText")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitRows") (EVar "rowsText"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (ELam ((PVar "facts")) (EApp (EVar "Ok") (ERecordCreate "Kept" ((fa "keptRows" (EFieldAccess (EVar "rows") "urBindings")) (fa "keptFacts" (EVar "facts"))))))))))))))
(DTypeSig false "keptDigest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "keptDigest" ((PVar "mid") (PVar "decls") (PVar "text")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "observedDecls") (EApp (EApp (EVar "omFromNames") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test"))))) (EVar "omEmpty"))) (EVar "mid")) (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls")))) (DoExpr (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "sha256Hex") (EVar "whole")) (EApp (EVar "sha256Hex") (EVar "text"))))))))
(DTypeSig false "withKept" (TyFun (TyCon "Kept") (TyFun (TyCon "UnitOut") (TyCon "UnitOut"))))
(DFunDef false "withKept" ((PVar "kept") (PVar "out")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EBinOp "++" (EFieldAccess (EVar "rows") "urBindings") (EFieldAccess (EVar "kept") "keptRows")))))) (fa "outFacts" (EApp (EVar "mergedUnitFacts") (EListLit (EFieldAccess (EVar "out") "outFacts") (EFieldAccess (EVar "kept") "keptFacts")))))))))
(DTypeSig false "privyTo" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "privyTo" ((PVar "pairs") (PVar "closures") (PVar "mids")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (DoLet false false (PVar "subjects") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "pair")) (ELet false PWild (EAnnot (EVar "pair") (TyCon "SiblingPair")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (ELit (LString "core"))) (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (EVar "mid"))) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSubject")) (EVar "seen"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "pair") "spSibling") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSibling")) (EVar "seen")))) (EApp (EVar "Some") (EFieldAccess (EVar "pair") "spSubject")) (EVar "None"))))) (EVar "pairs"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "subjects")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "subjects")) (EVar "omEmpty")))) (EVar "acc"))))))) (EVar "omEmpty")) (EVar "mids")))
(DTypeSig false "subjectsOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "subjectsOf" ((PVar "privy")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "BM.entries") (EVar "privy")))) (EVar "omEmpty")))
(DData Private "UnitRun" () ((variant "UnitRun" (ConNamed (field "runDir" (TyCon "String")) (field "runRequirement" (TyCon "ManifestRequirement")) (field "runProfile" (TyApp (TyCon "Option") (TyCon "String"))) (field "runConfig" (TyCon "PassConfig")) (field "runDomain" (TyCon "RuntimeExternDomain")) (field "runSource" (TyCon "String")) (field "runUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runEntry" (TyCon "String")) (field "runIdentity" (TyCon "PackageIdentity")) (field "runClosures" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "runSorted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runStore" (TyApp (TyCon "Option") (TyCon "UnitStore"))) (field "runKeyConfig" (TyCon "KeyConfig")) (field "runFiles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "runBodyLimit" (TyApp (TyCon "Option") (TyCon "Int"))) (field "runTypeNames" (TyApp (TyCon "List") (TyCon "String"))) (field "runFileList" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "runParsed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runPrivy" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runSubjects" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "runBrought" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runBroughtParsed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Private "UnitState" () ((variant "UnitState" (ConNamed (field "stOuts" (TyApp (TyCon "OrdMap") (TyCon "UnitOut"))) (field "stKept" (TyApp (TyCon "OrdMap") (TyCon "Kept"))) (field "stStored" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stIfaces" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stBodies" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "stShared" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "stBodyUnits" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "stFacts" (TyCon "ProgramFacts")) (field "stFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "stEntry" (TyCon "String")) (field "stEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "withStored" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState"))))))
(DFunDef false "withStored" ((PVar "mid") (PVar "key") (PVar "handed") (PVar "state")) (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EVar "handed")) (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "key")) (EFieldAccess (EVar "state") "stStored")))))))
(DTypeSig false "withHanded" (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withHanded" ((PVar "mid") (PVar "handed") (PVar "state")) (ERecordUpdate (EVar "state") ((fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "handed") "handedDigest")) (EFieldAccess (EVar "state") "stIfaces"))) (fa "stBodies" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "mid") (EVar "digest"))) (EVar "acc"))))) (EFieldAccess (EVar "state") "stBodies")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stShared" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")) (EVar "acc")))) (EFieldAccess (EVar "state") "stShared")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stBodyUnits" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EFieldAccess (EVar "state") "stBodyUnits"))))))
(DTypeSig false "withBodiesOf" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "UnitState"))))))
(DFunDef false "withBodiesOf" (PWild (PList) (PVar "state")) (EVar "state"))
(DFunDef false "withBodiesOf" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (EApp (EVar "readSealed") (EVar "iface")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EApp (EVar "handedOf") (EVar "text"))) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "known") ((fa "stIfaces" (EFieldAccess (EVar "state") "stIfaces")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state"))))))) (arm PWild () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig true "emitUnits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "UnitStore")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))))
(DFunDef false "emitUnits" ((PVar "dir") (PVar "store") (PVar "requirement") (PVar "profile") (PVar "config") (PVar "domain") (PVar "facts") (PVar "srcName") (PVar "files") (PVar "parsed") (PVar "units")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons (PTuple (PVar "mid") PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "units"))))) (DoLet false false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config"))) (DoLet false false (PVar "bodyLimit") (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "files"))) (arm (PCon "None") () (EApp (EVar "refuse") (ELit (LString "units: the program has more types or files than ids")))) (arm (PCon "Some" (PVar "identity")) () (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (EVar "entry")) (EVar "units"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "requirement")) (fa "runProfile" (EVar "profile")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "units")) (fa "runEntry" (EVar "entry")) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "units"))) (fa "runStore" (EVar "store")) (fa "runKeyConfig" (EVar "keyConfig")) (fa "runFiles" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "file"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "file")) (EVar "acc")))) (EVar "omEmpty")) (EVar "files"))) (fa "runBodyLimit" (EVar "bodyLimit")) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EVar "files")) (fa "runParsed" (EVar "parsed")) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "units"))) (fa "runBroughtParsed" (EApp (EVar "broughtNames") (EVar "parsed")))))) (DoLet false false (PVar "start") (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stKept" (EVar "omEmpty")) (fa "stStored" (EVar "omEmpty")) (fa "stIfaces" (EVar "omEmpty")) (fa "stBodies" (EVar "omEmpty")) (fa "stShared" (EVar "omEmpty")) (fa "stBodyUnits" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit)) (fa "stEntry" (ELit (LString ""))) (fa "stEntryReads" (EListLit))))) (DoLet false false (PVar "jobs") (EApp (EVar "unitJobs") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "jobs") (ELit (LInt 1))) (EApp (EVar "isSome") (EVar "store"))) (EApp (EVar "not") (EApp (EVar "isRoundTrip") (ELit LUnit)))) (EApp (EApp (EApp (EApp (EVar "fillStore") (EVar "run")) (EVar "jobs")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EVar "entry")))) (EVar "units"))) (EVar "start")) (EVar "start"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (ELit (LInt 0))) (EVar "units")) (EVar "filled")))))))))
(DExtern false "medakaUnitFork" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitFailed" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitJoin" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DExtern false "medakaUnitTryTo" (TyFun (TyCon "String") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitTried" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DTypeSig false "unitJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitJobs" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_JOBS"))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "text"))))) (arm (PCon "None") () (ELit (LInt 1)))))
(DTypeSig false "fillStore" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "fillStore" ((PVar "run") (PVar "jobs") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "claims") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/claims."))) (EApp (EVar "$core.display") (EApp (EVar "processIdRaw") (ELit LUnit)))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "claims")) (arm (PCon "Err" PWild) () (EVar "state")) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))))) (DoLet false false (PVar "started") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startWorker") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EVar "jobs")))) (DoLet false false (PVar "worked") (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoLet false false (PVar "joined") (EApp (EVar "medakaUnitJoin") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (arm (PCon "Ok" (PVar "mid")) () (EApp (EVar "againWithBodies") (EVar "mid"))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "started")) (EBinOp "/=" (EVar "joined") (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed")))) (DoExpr (EVar "worked"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "claim")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString "")))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "claims"))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EVar "claims")))) (DoExpr (ERecordUpdate (EVar "worked") ((fa "stFiles" (EListLit))))))))))))))
(DTypeSig false "attempted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))
(DFunDef false "attempted" (PWild) (ELit LUnit))
(DTypeSig false "startWorker" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Int")))))))
(DFunDef false "startWorker" ((PVar "run") (PVar "claims") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitFork") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 0)))) (DoExpr (ELit (LInt 0)))) (EVar "pid")))))
(DTypeSig false "work" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "work" ((PVar "run") (PVar "claims") (PVar "pending0") (PVar "state0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state")) (EVar "state")) (clause ((PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pass") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "attempt") (EVar "run")) (EVar "claims"))) (EApp (EApp (EApp (EApp (EVar "Pass") (EVar "state")) (EListLit)) (EListLit)) (EVar "False"))) (EVar "pending"))) (DoExpr (EIf (EFieldAccess (EVar "pass") "passMoved") (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")) (EMatch (EFieldAccess (EVar "pass") "passWaiting") (arm (PList) () (EFieldAccess (EVar "pass") "passState")) (arm (PVar "waiting") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "awaitStored") (EVar "run")) (EVar "claims")) (EFieldAccess (EVar "pass") "passState")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")))))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "state0"))))
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "passState" (TyCon "UnitState")) (field "passLeft" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "passWaiting" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "passMoved" (TyCon "Bool"))))) ())
(DTypeSig false "attempt" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Pass") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect ("IO") None (TyCon "Pass")))))))
(DFunDef false "attempt" ((PVar "run") (PVar "claims") (PVar "pass") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "pass") "passState")) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "other")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces")))) (EVar "others"))) (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))))) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple PWild PWild (PCon "None")) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))))) (arm (PTuple PWild PWild (PCon "Some" PWild)) ((GBool (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EVar "decls")))) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (EVar "mid")))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))))) (arm (PTuple PWild PWild (PCon "Some" (PVar "w"))) () (EMatch (EApp (EVar "makeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))) (fa "passWaiting" (EBinOp "::" (ETuple (EVar "mid") (EVar "w")) (EFieldAccess (EVar "pass") "passWaiting")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass")))) (arm (PCon "Ok" (PVar "ready")) () (EBlock (DoLet false false (PVar "after") (EApp (EVar "Ref") (EVar "ready"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (ELam ((PVar "lowered")) (EApp (EApp (EVar "$setRef") (EVar "after")) (EVar "lowered")))) (EVar "ready"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "after") "value") "stStored")) (arm (PCon "Some" (PVar "stored")) () (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (EVar "stored")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EFieldAccess (EVar "after") "value"))))))))))))))))))))
(DTypeSig false "awaitStored" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))))
(DFunDef false "awaitStored" ((PVar "run") (PVar "claims") (PVar "state") (PVar "waiting")) (ELetGroup ((lgb "poll" (clause ((PLit LUnit)) (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "mid") (PVar "weak"))) (EApp (EVar "isSome") (EApp (EApp (EVar "storedUnit") (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EApp (EVar "Some") (EVar "weak"))))))) (EVar "waiting")) (ELit LUnit) (EMatch (EApp (EVar "medakaUnitFailed") (ELit LUnit)) (arm (PLit (LInt 0)) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EVar "poll") (ELit LUnit))))) (arm (PLit (LInt 2)) () (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (arm PWild () (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed"))))))))) (EApp (EVar "poll") (ELit LUnit))))
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "message")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "message"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig false "missedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "missedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/heads.missed"))))
(DTypeSig false "againWithBodies" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againWithBodies" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitWarnedEnv"))) (ELit (LString "=1"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not hold the unit of ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on without its bodies; the program is emitted again with every body")))))
(DTypeSig true "againUnserved" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againUnserved" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the module store does not serve ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on as its heads; the program is emitted again with every body")))))
(DTypeSig false "againWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "againWith" ((PVar "env") (PVar "why")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "standsIn") (ELit LUnit))) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "ePutStrLn") (EVar "why")) (ELit LUnit))) (DoLet false false (PVar "again") (EApp (EApp (EVar "runCommand") (ELit (LString "/usr/bin/env"))) (EBinOp "++" (EVar "env") (EBinOp "::" (EApp (EVar "executablePath") (ELit LUnit)) (EApp (EVar "args") (ELit LUnit)))))) (DoExpr (EMatch (EVar "again") (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoExpr (EApp (EVar "putStr") (EVar "out"))) (DoExpr (EApp (EVar "stageExit") (EVar "code"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the emission could not be run again: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))))
(DTypeSig true "standsIn" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "standsIn" ((PLit LUnit)) (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (EVar "siblingTargetEnv"))) (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "siblingStandInsEnv"))) (ELit (LString "")))))
(DTypeSig false "headsEnv" (TyCon "String"))
(DFunDef false "headsEnv" () (ELit (LString "MEDAKA_UNIT_HEADS")))
(DTypeSig false "emitFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitFrom" ((PVar "run") PWild (PList) (PVar "state")) (EBlock (DoLet false false (PVar "listed") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EVar "reverse") (EFieldAccess (EVar "state") "stFiles"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/manifest")))) (EVar "listed")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "saveRecord") (EVar "run")) (EVar "state")))))))
(DFunDef false "emitFrom" ((PVar "run") (PVar "n") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple (PCon "Some" (PTuple (PVar "file") (PVar "handed"))) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ERecordUpdate (EVar "found") ((fa "stFiles" (EBinOp "::" (EVar "file") (EFieldAccess (EVar "found") "stFiles"))))))))) (arm PWild ((GBool (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EVar "decls")))) (EApp (EVar "againWithBodies") (EVar "mid"))) (arm PWild () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EApp (EVar "Some") (EVar "n"))) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EVar "ready")))))))))))
(DTypeSig false "visibleTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "visibleTo" ((PVar "run") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen")))) (EFieldAccess (EVar "run") "runUnits")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "other") (EVar "mid")) (EBinOp "/=" (EVar "other") (ELit (LString "core")))) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EFieldAccess (EVar "run") "runSorted"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "other") (ELit (LString "core"))) (EBinOp "/=" (EVar "mid") (ELit (LString "core")))))) (EFieldAccess (EVar "run") "runSorted")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "others"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "==" (EVar "other") (EVar "mid")))) (EFieldAccess (EVar "run") "runSorted")))))))))
(DTypeSig false "readBack" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readBack" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readBack" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stOuts"))))) (EMatch (EApp (EApp (EVar "readStored") (EVar "store")) (EVar "key")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state")))))) (arm PWild () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig false "readFor" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState"))))))))
(DFunDef false "readFor" ((PVar "run") (PVar "mid") (PVar "visible") (PVar "state")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible")))) (EVar "state"))) (ELam ((PVar "ready")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (EVar "ready")))))
(DTypeSig false "readKept" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readKept" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readKept" ((PVar "run") (PCons (PVar "subject") (PVar "rest")) (PVar "state")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "subject")) (EFieldAccess (EVar "state") "stKept")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (EVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "subject")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) () (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": unreadable"))))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "keptOf") (EVar "text")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "kept")) () (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "stKept" (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "kept")) (EFieldAccess (EVar "state") "stKept"))))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "nothing holds what the unit of ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " keeps"))))))))
(DTypeSig false "withOut" (TyFun (TyCon "String") (TyFun (TyCon "UnitOut") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withOut" ((PVar "mid") (PVar "out") (PVar "state")) (EBlock (DoLet false false (PVar "facts") (EFieldAccess (EVar "state") "stFacts")) (DoExpr (ERecordUpdate (EVar "state") ((fa "stOuts" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "out")) (EFieldAccess (EVar "state") "stOuts"))) (fa "stFacts" (ERecordUpdate (EVar "facts") ((fa "pfBinders" (EApp (EApp (EMethodRef "map") (EApp (EVar "addBinderRows") (EFieldAccess (EFieldAccess (EVar "out") "outRows") "urBinders"))) (EFieldAccess (EVar "facts") "pfBinders")))))))))))
(DTypeSig false "hiddenOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))
(DFunDef false "hiddenOf" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "names") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "clausesRefs") (EVar "clauses"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "forwards") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EVar "acc"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "acc")))))) (EVar "omEmpty")) (EVar "unfoldings"))) (DoLet false false (PVar "read") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EApp (EApp (EMethodRef "filter") (EVar "isInterface")) (EVar "decls")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))))) (EVar "entries"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "ImplEntry" PWild PWild) () (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (arm (PCon "TopLevel" PWild) () (EListLit)))))) (EVar "unfoldings")))) (DoLet false false (PVar "told") (EApp (EApp (EApp (EVar "toldNames") (EVar "bodies")) (EVar "forwards")) (EVar "read"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "told"))))) (EVar "names"))) (EVar "omEmpty"))))))
(DTypeSig false "toldNames" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "toldNames" ((PVar "bodies") (PVar "forwards") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EVar "seen")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bodies"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "forwards")))) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))))) (EApp (EApp (EVar "go") (EVar "names")) (EVar "omEmpty"))))
(DTypeSig false "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "toldUnfolding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LinkedUnfolding") (TyCon "Bool"))))
(DFunDef false "toldUnfolding" ((PVar "hidden") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "hidden")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))
(DTypeSig false "seenFacts" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyCon "ProgramFacts")))))
(DFunDef false "seenFacts" ((PVar "run") (PVar "visible") (PVar "facts")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible"))) (EVar "omEmpty"))) (DoLet false false (PVar "units") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits"))) (EVar "omEmpty"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "pfExternSources" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "filter") (ELam ((PVar "source")) (ELet false PWild (EAnnot (EVar "source") (TyCon "ExternSource")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "units")))))))) (EFieldAccess (EVar "facts") "pfExternSources"))))))))
(DData Private "Lowering" () ((variant "Lowering" (ConNamed (field "lwText" (TyCon "String")) (field "lwTold" (TyCon "UnitFacts")) (field "lwRows" (TyCon "UnitRows")) (field "lwKept" (TyCon "Kept")) (field "lwFunctions" (TyApp (TyCon "List") (TyCon "String"))) (field "lwEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "lwNames" (TyApp (TyCon "List") (TyCon "String"))) (field "lwSymbols" (TyApp (TyCon "List") (TyCon "String"))) (field "lwBinders" (TyApp (TyCon "List") (TyCon "String"))) (field "lwTypes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "lowering" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit")))) (TyCon "Lowering"))))))))))
(DFunDef false "lowering" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported")) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "mergedUnitFacts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (ELet false PWild (EAnnot (EVar "out") (TyCon "UnitOut")) (EFieldAccess (EVar "out") "outFacts")))) (EVar "imported")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "unitDeclarations") (EVar "mid")) (EVar "visible"))) (DoLet false false (PVar "linked") (EApp (EVar "notingReads") (EApp (EApp (EVar "unitRows") (EVar "mid")) (EApp (EVar "rowsOver") (EVar "imported"))))) (DoLet false false (PTuple (PVar "lowered") (PVar "optimised") (PVar "initial")) (EApp (EApp (EApp (EApp (EVar "lowerUnit") (EVar "linked")) (EFieldAccess (EVar "run") "runConfig")) (EApp (EApp (EApp (EVar "seenFacts") (EVar "run")) (EVar "visible")) (EFieldAccess (EVar "state") "stFacts"))) (EVar "declarations"))) (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "contexts") (PVar "declFacts")) (EVar "lowered")) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))) (EVar "contexts")) (EVar "declFacts"))) (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PTuple (PVar "everyExposed") (PVar "exposedEntries")) (EApp (EApp (EApp (EVar "exposed") (EVar "run")) (EVar "declarations")) (EVar "optimised"))) (DoLet false false (PVar "everyUnfolding") (EApp (EApp (EVar "unfoldingRows") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "lowered"))) (DoLet false false (PVar "hidden") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hiddenOf") (EVar "run")) (EVar "mid")) (EVar "decls")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "everyExposed")))) (EVar "everyExposed")) (EVar "exposedEntries")) (EVar "everyUnfolding"))) (DoLet false false (PVar "exposedBinds") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "bind")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "bind"))) (EVar "hidden"))))) (EVar "everyExposed"))) (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "sited") (EVar "mid")) (EVar "exposedBinds")) (EVar "exposedEntries")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "toldUnfolding") (EVar "hidden"))) (EVar "everyUnfolding")))) (DoLet false false (PVar "input") (EApp (EApp (EApp (EApp (EApp (EVar "withUnit") (EVar "isEntry")) (EVar "foreign")) (EFieldAccess (EVar "handed") "sitedTables")) (EVar "hidden")) (EApp (EApp (EVar "withSelfChecks") (EVar "False")) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EVar "withProgramProfile") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runProfile") (EVar "None"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runRequirement") (EVar "RawUnchecked"))) (EFieldAccess (EVar "run") "runDomain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EFieldAccess (EVar "run") "runSource"))))))) (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "program"))) (DoLet false false (PVar "clash") (EApp (EVar "numTestClash") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))))) (DoExpr (EMatch (ETuple (EVar "clash") (EApp (EApp (EVar "strangers") (EVar "run")) (EVar "plan"))) (arm (PTuple (PCon "Some" (PVar "instance")) PWild) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": the instance "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"))))))) (arm (PTuple PWild (PAs "names" (PCons PWild PWild))) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": no program-wide id for "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "emitUnit") (EVar "input")) (EVar "plan")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))))) (arm (PCon "Ok" (PVar "emitted")) () (EBlock (DoLet false false (PVar "ownPlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "lowered"))) (DoExpr (EMatch (EApp (EApp (EVar "planPackage") (EVar "ownPlan")) (EVar "lowered")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "described")) () (EBlock (DoLet false false (PTuple (PVar "functions") (PVar "entries")) (EApp (EVar "bodyReads") (EVar "linked"))) (DoLet false false (PTuple (PVar "readBinds") (PVar "readEntries")) (EApp (EVar "bodiesRead") (EVar "linked"))) (DoLet false false (PVar "binders") (EApp (EVar "bindersAsked") (EVar "linked"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Lowering" ((fa "lwText" (EFieldAccess (EVar "emitted") "emText")) (fa "lwTold" (EFieldAccess (EVar "emitted") "emTold")) (fa "lwKept" (ERecordCreate "Kept" ((fa "keptRows" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden"))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "keptFacts" (EFieldAccess (EVar "emitted") "emKept"))))) (fa "lwRows" (ERecordCreate "UnitRows" ((fa "urBindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden")))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "urInstances" (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EVar "described") "instances")) (EFieldAccess (EVar "described") "methods"))) (fa "urUnfoldings" (EFieldAccess (EVar "handed") "sitedUnfoldings")) (fa "urBinds" (EFieldAccess (EVar "handed") "sitedBinds")) (fa "urEntries" (EFieldAccess (EVar "handed") "sitedEntries")) (fa "urBinders" (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "binderRowIn") (EFieldAccess (EFieldAccess (EVar "state") "stFacts") "pfBinders"))) (EApp (EApp (EVar "bodyBinderIds") (EVar "exposedBinds")) (EVar "exposedEntries"))))))) (fa "lwFunctions" (EVar "functions")) (fa "lwEntries" (EVar "entries")) (fa "lwNames" (EApp (EApp (EApp (EApp (EApp (EVar "namesRead") (EFieldAccess (EVar "linked") "linkedUnfoldings")) (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EVar "binders"))) (fa "lwSymbols" (EFieldAccess (EVar "emitted") "emDeclared")) (fa "lwBinders" (EVar "binders")) (fa "lwTypes" (EBinOp "++" (EApp (EApp (EApp (EVar "typesNamed") (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EFieldAccess (EVar "emitted") "emRosters")))))))))))))))))))
(DTypeSig false "namesRead" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "namesRead" ((PVar "unfoldings") (PVar "programs") (PVar "binds") (PVar "entries") (PVar "binders")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CMethod" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CDict" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple PWild (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "forwarded") (EVar "unfoldings")) (EVar "seen"))) (DoExpr (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "isOwnedName") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))) (EApp (EVar "hashKeys") (EVar "seen")))))))
(DTypeSig false "forwarded" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forwarded" ((PVar "unfoldings") (PVar "seen")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "added") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "count") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBlock (DoLet false false (PVar "target") (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EVar "name")) (arm (PCon "ImplEntry" (PVar "method") PWild) () (EVar "method")))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "target")) (EVar "seen"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "head")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "head")) (EVar "seen"))) (EVar "inner") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "head")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EBinOp "+" (EVar "inner") (ELit (LInt 1)))))))) (EDictApp "count")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EDictApp "count"))))))) (ELit (LInt 0))) (EVar "unfoldings"))) (DoExpr (EIf (EBinOp ">" (EVar "added") (ELit (LInt 0))) (EApp (EVar "go") (ELit LUnit)) (ELit LUnit))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "readsOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readsOf" ((PVar "run") (PVar "mid") (PVar "made") (PVar "mentioned")) (EBlock (DoLet false false (PVar "tokens") (EApp (EApp (EVar "writtenIn") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "capital") (EVar "name"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EFieldAccess (EVar "token") "tkText")))) (EVar "tokens")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "functionRead")) (EFieldAccess (EVar "made") "lwFunctions")) (EApp (EApp (EMethodRef "map") (EVar "entryRead")) (EFieldAccess (EVar "made") "lwEntries"))) (EApp (EApp (EMethodRef "map") (EVar "rowRead")) (EFieldAccess (EVar "made") "lwNames"))) (EApp (EApp (EMethodRef "map") (EVar "symbolRead")) (EFieldAccess (EVar "made") "lwSymbols"))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "signatureRead")) (EBinOp "++" (EVar "written") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "made") "lwNames")))) (EApp (EApp (EMethodRef "map") (EVar "typeRead")) (EApp (EVar "typesRead") (EVar "tokens")))) (EApp (EApp (EMethodRef "map") (EVar "heldRead")) (EFieldAccess (EVar "made") "lwTypes"))) (EVar "mentioned"))) (EVar "omEmpty")))) (EApp (EApp (EMethodRef "map") (EVar "headRead")) (EFieldAccess (EVar "made") "lwBinders"))) (EApp (EApp (EMethodRef "map") (EVar "keptRead")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy"))))))))
(DTypeSig false "writtenIn" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "writtenIn" ((PVar "run") (PVar "mid")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storePaths")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "identifierTokens") (EVar "text"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "typesRead" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesRead" ((PVar "tokens")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EListLit (EVar "name") (EApp (EVar "bareName") (EVar "name"))))) (EApp (EVar "typesWritten") (EVar "tokens"))))
(DTypeSig false "typesWritten" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesWritten" ((PVar "tokens")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "capital") (EFieldAccess (EVar "token") "tkText")) (EFieldAccess (EVar "token") "tkAfterDot")) (EFieldAccess (EVar "token") "tkInBrace")) (EApp (EVar "Some") (EFieldAccess (EVar "token") "tkText")) (EVar "None"))))) (EVar "tokens")))
(DTypeSig false "capital" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "capital" ((PVar "name")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
(DTypeSig false "namedTypes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "namedTypes" ((PVar "mid") (PVar "named") (PVar "visible")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EBinOp "==" (EVar "other") (ELit (LString "core")))) (ETuple (EVar "other") (EVar "decls")) (ETuple (EVar "other") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EMatch (EApp (EVar "typeAloneNames") (EVar "decl")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "named")))) (EVar "names"))) (arm (PCon "None") () (EVar "True"))))) (EVar "decls")))))) (EVar "visible")))
(DTypeSig false "readAlone" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "UnitOut")) (TyCon "UnitOut"))))))
(DFunDef false "readAlone" ((PVar "names") (PVar "symbols") (PVar "binders") (PTuple (PVar "owner") (PVar "out"))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "owner"))) (DoLet false false (PVar "read") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "names"))))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "read") (EFieldAccess (EVar "row") "lbName"))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "head")) (EApp (EApp (EVar "omHasKey") (EVar "head")) (EVar "binders")))) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "read") (EVar "name"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))))) (EFieldAccess (EVar "rows") "urUnfoldings")))))) (fa "outFacts" (EApp (EApp (EApp (EApp (EVar "unitFactsAmong") (EVar "owned")) (EVar "names")) (EVar "symbols")) (EFieldAccess (EVar "out") "outFacts"))))))))
(DTypeSig false "readCheck" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "UnitOut"))) (TyFun (TyCon "Lowering") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "readCheck" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported") (PVar "made")) (EIf (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_READ_CHECK"))) (EApp (EVar "Some") (ELit (LString "1")))) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "readAlone") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwNames")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwSymbols")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwBinders")) (EVar "omEmpty")))) (EVar "imported"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwTypes")) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EApp (EApp (EApp (EVar "namedTypes") (EVar "mid")) (EVar "named")) (EVar "visible"))) (EVar "state")) (EVar "alone")) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (ELit (LString "it does not lower against what it read by name alone")))) (arm (PCon "Ok" (PVar "again")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "again") "lwText") (EFieldAccess (EVar "made") "lwText")) (EApp (EVar "Err") (ELit (LString "its IR is another against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "again") "lwRows"))) (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "made") "lwRows")))) (EApp (EVar "Err") (ELit (LString "its rows are others against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "again") "lwTold")) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "made") "lwTold"))) (EApp (EVar "Err") (ELit (LString "its facts are others against what it read by name alone"))) (EApp (EVar "Ok") (ELit LUnit)))))))))))
(DTypeSig false "typesNamed" (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typesNamed" ((PVar "programs") (PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "name") (ELam ((PVar "n")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "/=" (EVar "n") (ELit (LString ""))) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "seen")) (ELit LUnit))))) (DoLet false false (PVar "record") (ELam ((PVar "n") (PVar "fields")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EApp (EDictApp "each") (EVar "name")) (EVar "fields")) (EApp (EVar "name") (EVar "n")))))) (DoLet false false (PVar "ofPat") (EApp (EVar "patNamed") (EVar "name"))) (DoLet false false (PVar "ofGuard") (ELam ((PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBind" (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CGBool" PWild) () (ELit LUnit))))) (DoLet false false (PVar "ofArm") (ELam ((PVar "arm")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofGuard")) (EVar "guards"))))) (arm (PCon "CArmAlt" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofGuard")) (EVar "guards")))))))) (DoLet false false (PVar "labels") (ELam ((PVar "fields")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CField" (PVar "f") PWild PWild)) (EVar "f"))) (EVar "fields")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "n") PWild) () (EIf (EApp (EVar "capital") (EApp (EVar "bareName") (EVar "n"))) (EApp (EVar "name") (EVar "n")) (ELit LUnit))) (arm (PCon "CRecord" (PVar "n") (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CFieldAccess" PWild (PVar "f") (PVar "n") PWild) () (EApp (EApp (EVar "record") (EVar "n")) (EListLit (EVar "f")))) (arm (PCon "CRecordUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CVariantUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CLam" (PVar "pats") PWild) () (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats"))) (arm (PCon "CLet" PWild (PVar "p") PWild PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CMatch" PWild (PVar "arms")) () (EApp (EApp (EDictApp "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CDecision" PWild (PVar "arms") PWild) () (EApp (EApp (EDictApp "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CLetGroup" (PVar "group") PWild) () (EApp (EApp (EDictApp "each") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats")))) (EVar "clauses")))) (EVar "group"))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EDictApp "each") (ELam ((PVar "stmt")) (EMatch (EVar "stmt") (arm (PCon "CSLet" PWild (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm PWild () (ELit LUnit))))) (EVar "stmts"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EVar "hashKeys") (EVar "seen")))))
(DTypeSig false "patNamed" (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EVar "name") (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "b")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps")))) (EApp (EApp (EDictApp "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EVar "name") (EVar "n"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "RecPatField" (PVar "f") PWild PWild (PVar "sub"))) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EVar "name") (EVar "f")) (ELit LUnit))) (DoExpr (EMatch (EMethodRef "sub") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p"))) (arm (PCon "None") () (ELit LUnit))))))) (EVar "fields")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit LUnit))
(DTypeSig false "lowerOne" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "lowerOne" ((PVar "run") (PVar "number") (PTuple (PVar "mid") (PVar "decls")) (PVar "visible") (PVar "weak") (PVar "next") (PVar "state")) (EBlock (DoLet false false (PVar "privy") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (DoLet false false (PVar "imported") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "other") PWild)) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stOuts")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "other")))) (EVar "privy")) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stKept")) (EVar "None"))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "Some" (PVar "kept"))) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EApp (EApp (EVar "withKept") (EVar "kept")) (EVar "out"))))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "None")) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EVar "out")))) (arm PWild () (EListLit))))) (EVar "visible"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "imported"))) (arm (PCon "Err" (PVar "refused")) () (EApp (EVar "refused") (ELit LUnit))) (arm (PCon "Ok" (PVar "made")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readCheck") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EVar "imported")) (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "made") "lwRows")) (DoLet false false (PVar "told") (EFieldAccess (EVar "made") "lwTold")) (DoLet false false (PTuple (PVar "signed") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EApp (EApp (EVar "toldDecls") (EVar "run")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "readsOf") (EVar "run")) (EVar "mid")) (EVar "made")) (EVar "mentioned"))) (DoLet false false (PVar "answer") (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (DoLet false false (PVar "key") (EMatch (EVar "weak") (arm (PCon "Some" (PVar "w")) ((GBool (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "strongKey") (EVar "w")) (EVar "reads")) (EVar "answer")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "isStored") (EBinOp "||" (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "isRoundTrip") (ELit LUnit)))) (DoLet false false (PVar "rowsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EVar "rows"))) (ELit (LString "")))) (DoLet false false (PVar "factsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EVar "told")) (ELit (LString "")))) (DoLet false false (PVar "kept") (EIf (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "keptText") (EFieldAccess (EVar "made") "lwKept")) (ELit (LString "")))) (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "mid"))) (DoLet false false (PVar "handed") (ERecordCreate "Handed" ((fa "handedDigest" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "restDigest") (EVar "run")) (EVar "mid")) (EVar "decls")) (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EApp (EApp (EVar "restRows") (EVar "owned")) (EVar "rows")))) (ELit (LString "")))) (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EApp (EApp (EVar "restOfUnitFacts") (EVar "owned")) (EVar "told"))) (ELit (LString "")))) (EVar "observed")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "read")))) (ELit (LString ""))))) (EVar "mentioned"))) (EVar "headless"))) (fa "handedBodies" (EIf (EApp (EVar "isSome") (EVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "bodyDigests") (EVar "rows")) (EApp (EApp (EApp (EVar "namedItems") (EVar "owned")) (EVar "rows")) (EVar "told"))) (EApp (EApp (EVar "headItems") (EVar "mid")) (EVar "rows"))) (EVar "signed")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EListLit (ETuple (EApp (EVar "keptRead") (EVar "mid")) (EApp (EApp (EApp (EVar "keptDigest") (EVar "mid")) (EVar "decls")) (EVar "kept")))))) (EListLit)))))) (DoLet false false (PVar "files") (EIf (EVar "isEntry") (EBlock (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "made") "lwText"))) (DoExpr (EApp (EVar "Ok") (ETuple (EListLit) (EVar "False"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "written") (EVar "run")) (EVar "mid")) (EVar "number")) (EVar "key")) (EVar "weak")) (EListLit (EFieldAccess (EVar "made") "lwText") (EVar "rowsText") (EVar "factsText") (EApp (EVar "handedText") (EVar "handed")) (EApp (EVar "joinNl") (EVar "reads")) (EVar "kept"))))) (DoExpr (EMatch (EVar "files") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "isKept"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "handedOn") (EVar "rows")) (EVar "told")) (EVar "rowsText")) (EVar "factsText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "out")) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state"))) (DoLet false false (PVar "held") (EMatch (EVar "key") (arm (PCon "Some" (PVar "k")) ((GBool (EVar "isKept"))) (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "after"))) (arm PWild () (EVar "after")))) (DoExpr (EApp (EVar "next") (ERecordUpdate (EVar "held") ((fa "stKept" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "run") "runSubjects")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "made") "lwKept")) (EFieldAccess (EVar "held") "stKept")) (EFieldAccess (EVar "held") "stKept"))) (fa "stFiles" (EBinOp "++" (EVar "file") (EFieldAccess (EVar "held") "stFiles"))) (fa "stEntry" (EIf (EVar "isEntry") (EFieldAccess (EVar "made") "lwText") (EFieldAccess (EVar "held") "stEntry"))) (fa "stEntryReads" (EIf (EVar "isEntry") (EVar "reads") (EFieldAccess (EVar "held") "stEntryReads")))))))))))))))))))))
(DTypeSig false "written" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))))))
(DFunDef false "written" ((PVar "run") (PVar "mid") (PVar "number") (PVar "key") (PVar "weak") (PVar "texts")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key") (EVar "weak") (EVar "texts")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k")) (PCon "Some" (PVar "w")) (PList (PVar "text") (PVar "rowsText") (PVar "factsText") (PVar "handedText") (PVar "readsText") (PVar "kept"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rowsPath") (PVar "factsPath") (PVar "ifacePath")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoLet false false (PVar "earlier") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "listed")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "fileLines") (EVar "listed")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoLet false false (PVar "kept") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "ll") (EVar "text")) (ETuple (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")) (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "text")) (ELit (LString "\n")))) (ETuple (EVar "rowsPath") (EApp (EVar "sealed") (EVar "rowsText"))) (ETuple (EVar "factsPath") (EApp (EVar "sealed") (EVar "factsText"))) (ETuple (EVar "ifacePath") (EApp (EVar "sealed") (EVar "handedText"))) (ETuple (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "readsText"))) (ETuple (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "kept"))) (ETuple (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EVar "k") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "candidateLimit") (ELit (LInt 1)))) (EVar "earlier")))) (ELit (LString "\n"))))))) (DoExpr (EMatch (ETuple (EVar "kept") (EVar "number")) (arm (PTuple (PCon "Ok" PWild) PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "ll")) (EVar "True")))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "None")) () (EApp (EVar "Err") (EVar "why"))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "Some" (PVar "n"))) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not take ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EVar "n")) (EVar "text"))))))))) (arm (PTuple PWild PWild PWild (PCons (PVar "text") PWild)) () (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "number"))) (EVar "text"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "not written: no text"))))))
(DTypeSig false "besideManifest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "besideManifest" ((PVar "run") (PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/u"))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "n")))) (ELit (LString ".ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "text")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "file")) (EVar "False")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not written: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "reason")))) (ELit (LString "")))))))))
(DTypeSig false "isRoundTrip" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRoundTrip" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_ROUNDTRIP"))) (EApp (EVar "Some") (ELit (LString "1")))))
(DTypeSig false "handedOn" (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))))
(DFunDef false "handedOn" ((PVar "rows") (PVar "told") (PVar "rowsText") (PVar "factsText")) (EIf (EApp (EVar "isRoundTrip") (ELit LUnit)) (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "back")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "back"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "rows do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "facts do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "told")))))))
(DTypeSig false "strangers" (TyFun (TyCon "UnitRun") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "strangers" ((PVar "run") (PVar "plan")) (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "planned")) () (EBlock (DoLet false false (PVar "found") (EAnnot (EVar "planned") (TyCon "IdentityPlan"))) (DoLet false false (PVar "known") (EFieldAccess (EVar "run") "runIdentity")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "types")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "types"))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "files")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "files")))) (EListLit) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "types"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "types"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "files"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "files"))))))))))
(DData Private "UnitRecord" () ((variant "UnitRecord" (ConNamed (field "recMid" (TyCon "String")) (field "recSource" (TyCon "String")) (field "recKey" (TyCon "String")) (field "recIface" (TyCon "String")) (field "recImports" (TyCon "String")) (field "recSees" (TyCon "String")) (field "recSurface" (TyCon "String"))))) ())
(DData Private "ProgramRecord" () ((variant "ProgramRecord" (ConNamed (field "prTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "prFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prUnits" (TyApp (TyCon "List") (TyCon "UnitRecord"))) (field "prEntry" (TyCon "String")) (field "prEntrySource" (TyCon "String")) (field "prEntryIr" (TyCon "String")) (field "prEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "recordMagic" (TyCon "String"))
(DFunDef false "recordMagic" () (ELit (LString "mdk-prog-7")))
(DTypeSig false "recordFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "recordFiles" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig false "lastPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".mids"))))))
(DTypeSig false "baseFiles" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "baseFiles" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (ELit (LString "base")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig false "recordMids" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recordMids" ((PVar "record")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits")) (EListLit (EFieldAccess (EVar "record") "prEntry"))))
(DTypeSig false "writeBase" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeBase" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "record") (PVar "entryIr")) (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record")))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "llPath") (EVar "entryIr")) (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body")))))))))))
(DTypeSig false "recordAt" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))
(DFunDef false "recordAt" ((PTuple (PVar "recPath") (PVar "llPath")) (PVar "files")) (EMatch (ETuple (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (EApp (EVar "readFile") (EVar "llPath"))) (arm (PTuple (PCon "Some" (PVar "record")) (PCon "Ok" (PVar "entryText"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "record") "prFiles") (EVar "files")))) (EApp (EVar "Some") (ETuple (EVar "record") (EVar "entryText")))) (arm PWild () (EVar "None"))))
(DTypeSig false "baseRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))))
(DFunDef false "baseRecord" ((PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false false (PVar "handed") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))) (EVar "files")))) (DoExpr (EMatch (EVar "handed") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) ((GBool (EApp (EApp (EApp (EVar "wholePair") (EVar "mids")) (EVar "record")) (EVar "entryText")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: this tree has no record of an emission, and plans from the one handed to it")))) (DoExpr (EVar "handed")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "handedRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))
(DFunDef false "handedRecord" ((PVar "store") (PVar "keyConfig")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false true (PVar "named") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "decodeRecord"))) (ELam ((PVar "record")) (ELet false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EApp (EVar "unconfined") (EVar "keyConfig"))) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record"))) (EIf (EBinOp "==" (EVar "recPath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EApp (EVar "Some") (EVar "record")) (EVar "None"))))))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "findMap") (EVar "named")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".rec")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "toOption") (EApp (EVar "listDir") (EVar "dir"))))))))))
(DTypeSig false "wholePair" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wholePair" ((PVar "mids") (PVar "record") (PVar "entryText")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "recordMids") (EVar "record")) (EVar "mids")) (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr"))))
(DTypeSig false "surfaceDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "surfaceDigest" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EVar "brought")) (EVar "among")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoExpr (EApp (EVar "sha256Hex") (EFieldAccess (EVar "parts") "opRest")))))
(DTypeSig false "importsDigest" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "importsDigest" ((PVar "decls")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "useModuleIds") (EVar "decls")))))
(DTypeSig false "seesDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "seesDigest" ((PVar "closures") (PVar "mid")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))))))
(DTypeSig false "encodeRecord" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "encodeRecord" ((PVar "record")) (EBlock (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EListLit (EVar "recordMagic"))) (EListLit (EListLit (ELit (LString "E")) (EFieldAccess (EVar "record") "prEntry") (EFieldAccess (EVar "record") "prEntrySource") (EFieldAccess (EVar "record") "prEntryIr")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EListLit (ELit (LString "T")) (EVar "name")))) (EFieldAccess (EVar "record") "prTypes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EListLit (ELit (LString "R")) (EVar "name")))) (EFieldAccess (EVar "record") "prEntryReads"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EListLit (ELit (LString "F")) (EVar "mid") (EVar "file")))) (EFieldAccess (EVar "record") "prFiles"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EListLit (ELit (LString "U")) (EFieldAccess (EVar "u") "recMid") (EFieldAccess (EVar "u") "recSource") (EFieldAccess (EVar "u") "recKey") (EFieldAccess (EVar "u") "recIface") (EFieldAccess (EVar "u") "recImports") (EFieldAccess (EVar "u") "recSees") (EFieldAccess (EVar "u") "recSurface")))) (EFieldAccess (EVar "record") "prUnits")))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EApp (EDictApp "all") (EVar "plainField"))) (EVar "rows")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (ELit (LString "\t")))) (EVar "rows"))) (ELit (LString "\n")))) (EVar "None")))))
(DTypeSig false "plainField" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainField" ((PVar "field")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\t"))) (EVar "field"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "field")))))
(DTypeSig false "decodeRecord" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))
(DFunDef false "decodeRecord" ((PVar "text")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "split") (ELit (LString "\t")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text")))) (arm (PCons (PList (PVar "magic")) (PCons (PList (PLit (LString "E")) (PVar "entry") (PVar "source") (PVar "ir")) (PVar "rest"))) ((GBool (EBinOp "==" (EVar "magic") (EVar "recordMagic")))) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "T")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "F")) (PVar "mid") (PVar "file")) () (EListLit (ETuple (EVar "mid") (EVar "file")))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "reads") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "R")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "units") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "U")) (PVar "mid") (PVar "src") (PVar "key") (PVar "iface") (PVar "imports") (PVar "sees") (PVar "surface")) () (EListLit (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "src")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees")) (fa "recSurface" (EVar "surface")))))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EMethodRef "length") (EVar "types")) (EApp (EMethodRef "length") (EVar "files"))) (EApp (EMethodRef "length") (EVar "reads"))) (EApp (EMethodRef "length") (EVar "units"))) (EApp (EMethodRef "length") (EVar "rest"))) (EApp (EVar "Some") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EVar "types")) (fa "prFiles" (EVar "files")) (fa "prUnits" (EVar "units")) (fa "prEntry" (EVar "entry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EVar "ir")) (fa "prEntryReads" (EVar "reads"))))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "saveRecord" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "saveRecord" ((PVar "run") (PVar "state")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EFieldAccess (EVar "run") "runUnits"))) (DoLet false false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runFileList")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits")))) (DoLet false false (PVar "last") (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recMid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recSource"))) (ELit (LString "")))) (EFieldAccess (EVar "u") "recSurface")) (EVar "acc"))))) (EVar "omEmpty")) (EBinOp "++" (EApp (EApp (EVar "lastSurfaces") (EVar "store")) (EVar "run")) (EVar "last")))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "decls")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unitRecordOf") (EVar "run")) (EVar "store")) (EVar "state")) (EVar "known")) (EVar "parsed")) (EVar "sees"))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "movedSince") (EVar "last")) (EVar "rows")) (arm (PCon "Some" (PVar "said")) () (EApp (EVar "ePutStrLn") (EVar "said"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "state") "stEntry") (ELit (LString ""))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "rows")) (EApp (EMethodRef "length") (EVar "others")))))) (EBlock (DoLet false false (PVar "record") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames")) (fa "prFiles" (EFieldAccess (EVar "run") "runFileList")) (fa "prUnits" (EVar "rows")) (fa "prEntry" (EFieldAccess (EVar "run") "runEntry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EApp (EVar "sha256Hex") (EFieldAccess (EVar "state") "stEntry"))) (fa "prEntryReads" (EFieldAccess (EVar "state") "stEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EVar "record")) (EApp (EVar "Some") (EFieldAccess (EVar "state") "stEntry")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EVar "record")) (EFieldAccess (EVar "state") "stEntry"))))) (arm PWild () (ELit LUnit))))))))
(DTypeSig false "movedSince" (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "movedSince" ((PVar "last") (PVar "rows")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "last"))) (DoLet false false (PVar "differing") (ELam ((PVar "pick")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "before")) (arm (PCon "Some" (PVar "was")) ((GBool (EBinOp "/=" (EApp (EVar "pick") (EVar "was")) (EApp (EVar "pick") (EVar "u"))))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid"))) (arm PWild () (EVar "None")))))) (EVar "rows")))) (DoLet false false (PVar "keys") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recKey"))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "keys")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "keys"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "rows"))))) (ELit (LString " have another key than at the last emission; another source: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recSource"))))))) (ELit (LString "; another interface digest: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recIface"))))))) (ELit (LString ""))))))))
(DTypeSig false "someOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "someOf" ((PVar "names")) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (ELit (LString "none")) (EIf (EBinOp "<=" (EApp (EMethodRef "length") (EVar "names")) (ELit (LInt 8))) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 8))) (EVar "names"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EBinOp "-" (EApp (EMethodRef "length") (EVar "names")) (ELit (LInt 8)))))) (ELit (LString " more"))))))
(DTypeSig false "unitRecordOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "UnitRecord"))))))))))
(DFunDef false "unitRecordOf" ((PVar "run") (PVar "store") (PVar "state") (PVar "known") (PVar "parsed") (PVar "sees") (PTuple (PVar "mid") (PVar "decls"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stIfaces"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key")) (PCon "Some" (PVar "iface"))) () (EApp (EVar "Some") (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EVar "decls")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))))) (fa "recSees" (EApp (EApp (EVar "seesDigest") (EVar "sees")) (EVar "mid"))) (fa "recSurface" (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "")))) (EVar "known")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))) (arm (PTuple (PCon "Some" (PVar "surface")) PWild) () (EVar "surface")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "written"))) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EVar "written"))))) (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EFieldAccess (EVar "run") "runBroughtParsed")) (EVar "omEmpty")) (EVar "mid")) (EVar "written"))) (arm PWild () (ELit (LString ""))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "writeRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "record") (PVar "entryIr")) (EBlock (DoLet false false (PVar "mids") (EApp (EVar "recordMids") (EVar "record"))) (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EFieldAccess (EVar "record") "prFiles")) (EVar "mids"))) (DoExpr (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EBinOp "++" (EMatch (EVar "entryIr") (arm (PCon "Some" (PVar "text")) () (EListLit (ETuple (EVar "llPath") (EVar "text")))) (arm (PCon "None") () (EListLit))) (EListLit (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EBinOp "++" (EApp (EVar "joinNl") (EVar "mids")) (ELit (LString "\n")))) (ETuple (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prEntry")) (EApp (EVar "sealed") (EVar "body"))))))))))))
(DTypeSig false "lastRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "sharedRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "sharedRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "entry")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (ELit (LString "any tree")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "entry"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "lastRecordOf" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "lastRecordOf" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "decodeRecord") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "entry")))) (EVar "decodeRecord")))))
(DTypeSig false "lastSurfaces" (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitRun") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "UnitRecord"))))))
(DFunDef false "lastSurfaces" ((PVar "store") (PVar "run")) (EMatch (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runEntry")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "forecastRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "forecastRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EApp (EVar "lastRecordOf") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (EApp (EApp (EVar "handedRecord") (EVar "store")) (EVar "keyConfig"))))
(DTypeSig true "bodiesWanted" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))))
(DFunDef false "bodiesWanted" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (ELet false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PTuple (PVar "mid") PWild PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString "")))) (ELet false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (ELam ((PVar "record")) (EApp (EApp (EApp (EApp (EVar "bodiesAgainst") (EVar "store")) (EVar "record")) (EApp (EApp (EVar "omFromPairs") (EVar "files")) (EVar "omEmpty"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods")))))))))))
(DTypeSig false "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresInterface") (EVar "inner")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "bodiesAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))
(DFunDef false "bodiesAgainst" ((PVar "store") (PVar "record") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "filed") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "record") "prFiles")) (EVar "omEmpty"))) (DoLet false false (PVar "recorded") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false true (PVar "held") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "u")) () (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "filed")))) (EApp (EVar "fileExists") (EVar "ll")))))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "moved") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EVar "held") (EVar "mid"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "units"))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sees")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "declaresInterface")) (EVar "decls")) (EApp (EApp (EDictApp "any") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EVar "moved"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "held") (ELit (LString "core"))) (EBinOp "<=" (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "omSize") (EVar "wanted"))) (EBinOp "*" (ELit (LInt 3)) (EApp (EMethodRef "length") (EVar "units"))))) (EApp (EVar "Some") (EVar "wanted")) (EVar "None")))))
(DData Abstract "PartPlan" () ((variant "PartPlan" (ConNamed (field "ppStore" (TyCon "UnitStore")) (field "ppRecord" (TyCon "ProgramRecord")) (field "ppEntryText" (TyCon "String")) (field "ppKeyConfig" (TyCon "KeyConfig")) (field "ppSource" (TyCon "String")) (field "ppChanged" (TyApp (TyCon "List") (TyCon "String"))) (field "ppLinks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "ppSees" (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))) ())
(DTypeSig true "nothingChanged" (TyFun (TyCon "PartPlan") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "plan")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "plan") "ppChanged")))
(DTypeSig false "partLimit" (TyCon "Int"))
(DFunDef false "partLimit" () (ELit (LInt 6)))
(DTypeSig false "partWidest" (TyCon "Int"))
(DFunDef false "partWidest" () (ELit (LInt 16)))
(DTypeSig false "partRounds" (TyCon "Int"))
(DFunDef false "partRounds" () (ELit (LInt 3)))
(DTypeSig false "askedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "askedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.asked"))))
(DTypeSig false "whyPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "whyPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.why"))))
(DTypeSig false "saidPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "saidPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.said"))))
(DTypeSig false "gaveUp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "gaveUp" ((PVar "dir") (PVar "why")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "partWithout" (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "partWithout" ((PVar "plan") (PVar "mods")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0")))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "lowered")) (EApp (EApp (EDictApp "any") (EVar "declaresInterface")) (EVar "decls"))) (EVar "None") (EApp (EVar "Some") (EVar "mid"))))) (EVar "mods"))) (EVar "omEmpty"))))))
(DTypeSig false "unservedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unservedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.unserved"))))
(DTypeSig true "partUnserved" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "partUnserved" ((PVar "dir") (PVar "mid")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (EVar "mid")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "wholeSaid" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "wholeSaid" ((PVar "why")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the whole program is emitted: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))
(DTypeSig true "partPlanOf" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "partPlanOf" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_PART"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (EApp (EApp (EApp (EApp (EApp (EVar "planIn") (EVar "store")) (EApp (EVar "configOf") (EVar "config"))) (EVar "srcName")) (EVar "files")) (EVar "mods"))))))
(DTypeSig false "planIn" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "planIn" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mods")) (EBlock (DoLet false false (PVar "mids") (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "files")) (EVar "mids"))) (EVar "files")) (arm (PCon "Some" (PVar "own")) () (EApp (EVar "Some") (EVar "own"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "baseRecord") (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planAgainst") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "mods")) (EVar "mids")) (EVar "record")) (EVar "entryText"))) (arm (PCon "None") () (EBlock (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "wholeSaid") (EApp (EApp (EVar "otherModules") (EApp (EVar "fileLines") (EVar "text"))) (EVar "mids")))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "otherModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "otherModules" ((PVar "last") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromNames") (EVar "last")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromNames") (EVar "now")) (EVar "omEmpty"))) (DoLet false false (PVar "new") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "before"))))) (EVar "now"))) (DoLet false false (PVar "gone") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "after"))))) (EVar "last"))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "new")) (EApp (EMethodRef "isEmpty") (EVar "gone"))) (EIf (EBinOp "==" (EVar "last") (EVar "now")) (ELit (LString "the record of the last emission cannot be read, or is of other files")) (ELit (LString "its modules are not in the order of the last emission"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "its modules are not those of the last emission; new: ")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "new")))) (ELit (LString "; gone: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "gone")))) (ELit (LString "")))))))
(DTypeSig false "planAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))))
(DFunDef false "planAgainst" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "mods") (PVar "mids") (PVar "record") (PVar "entryText")) (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "changed") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromNames") (EVar "mids")) (EVar "omEmpty"))) (DoLet false false (PVar "brought") (EApp (EVar "broughtNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods")))) (DoLet false false (PVar "sameSurface") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed"))) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (EBinOp "&&" (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "u") "recMid")) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EVar "brought")) (EVar "among")) (EVar "mid")) (EVar "decls")) (EFieldAccess (EVar "u") "recSurface"))))) (EVar "mods")))))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") PWild (PVar "decls"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "decls")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))) (DoLet false false (PVar "relinked") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "/=" (EApp (EApp (EMethodRef "map") (EVar "importsDigest")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written"))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recImports"))))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "closures") (EIf (EApp (EMethodRef "isEmpty") (EVar "relinked")) (EVar "omEmpty") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods"))))) (DoLet false false (PVar "seeingMore") (EIf (EApp (EMethodRef "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "==" (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recSees"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits")))) (DoLet false false (PVar "unmet") (EIf (EBinOp "/=" (EBinOp "++" (EVar "recorded") (EListLit (EFieldAccess (EVar "record") "prEntry"))) (EVar "mids")) (EApp (EVar "Some") (ELit (LString "its modules are not those of the last emission"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "record") "prEntry")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "record") "prEntrySource"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "record") "prEntry"))) (ELit (LString " changed")))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "core"))))) (EVar "changed")) (EApp (EVar "Some") (ELit (LString "the prelude changed"))) (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "changed")) (EVar "partLimit")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "changed"))))) (ELit (LString " modules changed, and a part starts from at most "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "partLimit")))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "sameSurface")) (EFieldAccess (EVar "record") "prUnits"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "sameSurface") (EVar "u"))))) (EFieldAccess (EVar "record") "prUnits")))))) (ELit (LString " changed in more than function bodies, signatures and constructors")))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "seeingMore"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EVar "relinked"))))) (ELit (LString " imports other modules, and "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "seeingMore")))) (ELit (LString " see other modules for it")))) (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EApp (EVar "fileExists") (EVar "ll"))))))) (EVar "kept")))) (EApp (EVar "Some") (ELit (LString "the store no longer holds every unit of the last emission"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "unmet") (arm (PCon "Some" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "None")))) (arm (PCon "None") () (EApp (EVar "Some") (ERecordCreate "PartPlan" ((fa "ppStore" (EVar "store")) (fa "ppRecord" (EVar "record")) (fa "ppEntryText" (EVar "entryText")) (fa "ppKeyConfig" (EVar "keyConfig")) (fa "ppSource" (EVar "srcName")) (fa "ppChanged" (EVar "changed")) (fa "ppLinks" (EIf (EApp (EMethodRef "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "u") "recMid") (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written")))) (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")))) (EVar "None"))))) (EFieldAccess (EVar "record") "prUnits")))) (fa "ppSees" (ELam (PWild) (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods")))))))))))))
(DTypeSig true "partEntryText" (TyFun (TyCon "PartPlan") (TyCon "String")))
(DFunDef false "partEntryText" ((PVar "plan")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " as Part"))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "n")))) (ELit (LString ""))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "plan") "ppChanged")))) (ELit (LString "\n\nmain = ()\n"))))
(DTypeSig true "emitRecorded" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitRecorded" ((PVar "dir") (PVar "plan")) (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EVar "dir")) (EVar "plan")) (EVar "omEmpty")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: no module changed since the last emission")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EVar "dir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppRecord")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "plan") "ppEntryText")))))))
(DTypeSig false "writePartManifest" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "writePartManifest" ((PVar "dir") (PVar "plan") (PVar "keys")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EFieldAccess (EVar "plan") "ppStore")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "u") "recKey")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "keys"))))) (DoExpr (EVar "ll")))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/manifest")))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "listed")) (ELit (LString "\n")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "reason")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "typeModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeModule" ((PVar "word")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "word")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "word"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "emitPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "emitPart" ((PVar "dir") (PVar "plan") (PVar "config") (PVar "domain") (PVar "facts") (PVar "sources") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "srcName") (EFieldAccess (EVar "plan") "ppSource")) (DoLet false false (PVar "part") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons PWild (PVar "others")) () (EApp (EVar "reverse") (EVar "others"))) (arm (PList) () (EListLit)))) (DoLet false false (PVar "asPlanned") (EApp (EApp (EDictApp "all") (ELam ((PVar "mid")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")))) (EBinOp "==" (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EVar "files")) (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EFieldAccess (EVar "record") "prFiles")))))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoLet false false (PVar "keptNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "typeModule") (EVar "name"))) (EVar "changed"))))) (EFieldAccess (EVar "record") "prTypes"))) (DoLet false false (PVar "typeNames") (EBinOp "++" (EVar "keptNames") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "changed")) (EVar "decls") (EListLit)))) (EVar "part"))))) (EVar "omEmpty"))))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "record") "prFiles"))) (DoLet false false (PVar "planned") (EMatch (ETuple (EApp (EApp (EVar "planNamedIdentity") (EFieldAccess (EVar "record") "prTypes")) (EVar "files")) (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EVar "files"))) (arm (PTuple (PCon "Some" (PVar "before")) (PCon "Some" (PVar "now"))) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "before") "types")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "now") "types"))))) (EVar "keptNames")))) (EApp (EVar "Some") (EVar "now"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "planned") (arm (PCon "None") ((GBool (EVar "asPlanned"))) (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "the types of the changed modules move the id of a type another module declares")))) (arm (PCon "Some" (PVar "identity")) ((GBool (EVar "asPlanned"))) (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "part"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "part")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "RawUnchecked")) (fa "runProfile" (EVar "None")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "part")) (fa "runEntry" (ELit (LString ""))) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "part"))) (fa "runStore" (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppStore"))) (fa "runKeyConfig" (EFieldAccess (EVar "plan") "ppKeyConfig")) (fa "runFiles" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "file"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "file")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "record") "prFiles"))) (fa "runBodyLimit" (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EFieldAccess (EVar "record") "prFiles")) (fa "runParsed" (EListLit)) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "part"))) (fa "runBroughtParsed" (EVar "omEmpty"))))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "start") (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stKept" (EVar "omEmpty")) (fa "stStored" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recKey")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stIfaces" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recIface")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stBodies" (EVar "omEmpty")) (fa "stShared" (EVar "omEmpty")) (fa "stBodyUnits" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit)) (fa "stEntry" (ELit (LString ""))) (fa "stEntryReads" (EFieldAccess (EVar "record") "prEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partFrom") (EVar "run")) (EVar "plan")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "run") "runSorted"))) (EVar "start"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "a changed module is not the one the part was planned from"))))))))
(DTypeSig true "loadedDigests" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "loadedDigests" ((PVar "prelude") (PVar "mods")) (EMatch (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods")) (arm (PCon "Some" (PVar "store")) () (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "None") () (EVar "omEmpty"))))
(DTypeSig true "attemptPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyFun (TyCon "PartPlan") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Bool"))))))
(DFunDef false "attemptPart" ((PVar "dir") (PVar "plan") (PVar "attempt")) (ELetGroup ((lgb "go" (clause ((PVar "rounds") (PVar "current")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (ELit (LString ""))))) (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitTryTo") (EApp (EVar "saidPath") (EVar "dir")))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "attempt") (EVar "current"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (DoExpr (EVar "False"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "pid") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "medakaUnitTried") (EVar "pid")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EVar "saidPath") (EVar "dir"))))))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "partSaid") (EVar "plan")) (EVar "current")))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "current") "ppEntryText"))) (DoExpr (EVar "True"))) (EIf (EBinOp "<=" (EVar "pid") (ELit (LInt 0))) (EVar "False") (EMatch (EApp (EVar "readFile") (EApp (EVar "unservedPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "mid")) ((GBool (EBinOp "/=" (EVar "mid") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EVar "againUnserved") (EVar "mid"))) (DoExpr (EVar "False")))) (arm PWild () (EApp (EApp (EVar "widened") (EVar "rounds")) (EVar "current"))))))))))) (lgb "widened" (clause ((PVar "rounds") (PVar "current")) (EMatch (EApp (EApp (EVar "joining") (EVar "current")) (EApp (EVar "askedPath") (EVar "dir"))) (arm (PCon "Ok" (PCon "Some" (PVar "wider"))) ((GBool (EBinOp ">" (EVar "rounds") (ELit (LInt 1))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "wider"))) (arm (PCon "Ok" (PCon "Some" PWild)) () (EApp (EVar "whole") (EBinOp "++" (EBinOp "++" (ELit (LString "units still read what moved after ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "partRounds")))) (ELit (LString " attempts"))))) (arm (PCon "Ok" (PCon "None")) () (EMatch (EApp (EVar "readFile") (EApp (EVar "whyPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "why")) ((GBool (EBinOp "/=" (EVar "why") (ELit (LString ""))))) (EApp (EVar "whole") (EVar "why"))) (arm PWild () (EVar "False")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "whole") (EVar "why")))))) (lgb "whole" (clause ((PVar "why")) (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "False")))))) (EApp (EApp (EVar "go") (EVar "partRounds")) (EVar "plan"))))
(DTypeSig false "joining" (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PartPlan")))))))
(DFunDef false "joining" ((PVar "plan") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (EVar "omEmpty"))) (DoLet false false (PVar "asked") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "fileLines") (EVar "text")))) (EVar "omEmpty"))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "recorded")))) (EVar "asked"))) (EApp (EVar "Err") (ELit (LString "a unit that read what moved is not in the record"))) (EIf (EBinOp ">" (EBinOp "+" (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "ppChanged")) (EApp (EMethodRef "length") (EVar "asked"))) (EVar "partWidest")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "asked"))))) (ELit (LString " more units read what moved ("))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "asked")))) (ELit (LString "), and a part holds at most "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "partWidest")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordUpdate (EVar "plan") ((fa "ppChanged" (EBinOp "++" (EFieldAccess (EVar "plan") "ppChanged") (EVar "asked"))))))))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig false "partSaid" (TyFun (TyCon "PartPlan") (TyFun (TyCon "PartPlan") (TyCon "String"))))
(DFunDef false "partSaid" ((PVar "plan") (PVar "lowered")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EFieldAccess (EVar "lowered") "ppChanged")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission, and no other unit is lowered again")))) (arm (PVar "readers") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "readers")))) (ELit (LString " read what moved and are lowered again, and no other unit is"))))))))
(DTypeSig false "partFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "partFrom" ((PVar "run") (PVar "plan") (PVar "pending") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state") (PVar "asked")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")))) (EFieldAccess (EVar "plan") "ppChanged"))) (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (ELit (LString "a unit of the part took no key"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EApp (EApp (EApp (EVar "finishPart") (EVar "run")) (EVar "plan")) (EVar "state")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EFieldAccess (EVar "run") "runDir"))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "asked")) (ELit (LString "\n")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (clause ((PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state0") (PVar "asked")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "==" (EFieldAccess (EVar "u") "recMid") (EVar "mid"))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits")) (arm (PCon "Some" (PVar "recorded")) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible")))) (EVar "state0"))) (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoLet false false (PVar "next") (ELam ((PVar "after")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stIfaces")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stStored"))) (arm (PTuple (PCon "Some" (PVar "digest")) (PCon "Some" (PVar "now"))) ((GBool (EBinOp "==" (EVar "digest") (EFieldAccess (EVar "recorded") "recIface")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "run")) (EVar "plan")) (EVar "mid")) (EFieldAccess (EVar "recorded") "recKey")) (EVar "now")) (arm (PCon "Ok" (PVar "readers")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "after")) (EBinOp "++" (EVar "readers") (EVar "asked")))) (arm (PCon "Err" (PVar "why")) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " tells otherwise"))))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " hands every unit that sees it something else")))))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (EApp (EVar "next") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))) (arm (PTuple PWild PWild (PCon "Some" PWild)) () (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "the store does not hold what ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " sees"))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EVar "next")) (EVar "ready"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is lowered under no key"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is no unit of the last emission"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pending")) (EVar "start")) (EListLit))))
(DTypeSig false "readersOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "readersOf" ((PVar "run") (PVar "plan") (PVar "mid") (PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "was") (EVar "now")))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "before")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "was"))) (DoLet false false (PTuple PWild PWild PWild (PVar "after")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "now"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "before")) (EApp (EVar "readSealed") (EVar "after"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "movedBodies") (EFieldAccess (EApp (EVar "handedOf") (EVar "a")) "handedBodies")) (EFieldAccess (EApp (EVar "handedOf") (EVar "b")) "handedBodies"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "moved")) (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntryReads")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntry"))) (ELit (LString " read what")))) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")) (EVar "None") (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EApp (EVar "fileLines") (EVar "text")))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EListLit)) (EBlock (DoLet false false (PVar "sees") (EApp (EFieldAccess (EVar "plan") "ppSees") (ELit LUnit))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "reader")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "reader")) (EVar "sees")))))) (EVar "asked"))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the store does not hold what")))))))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "there is no store to say what"))))))
(DTypeSig false "movedBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "movedBodies" ((PVar "was") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromPairs") (EVar "was")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromPairs") (EVar "now")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "before")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after"))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "was")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "now"))))) (EVar "omEmpty")))))
(DTypeSig false "finishPart" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "finishPart" ((PVar "run") (PVar "plan") (PVar "state")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "units") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "mid") PWild PWild)) (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppLinks")) (arm (PCon "Some" (PTuple PWild (PVar "imports") (PVar "sees"))) () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees"))))) (arm (PCon "None") () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key"))))))) (arm PWild () (EVar "u")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EFieldAccess (EVar "run") "runDir")) (EVar "plan")) (EFieldAccess (EVar "state") "stStored")) (arm (PCon "Err" PWild) () (EApp (EVar "stageExit") (ELit (LInt 1)))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "now") (ERecordUpdate (EVar "record") ((fa "prUnits" (EVar "units")) (fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppSource")) (EVar "now")) (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppEntryText")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EVar "now")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))))))
