# META
source_lines=3458
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex.mdk — cross-file reference index (#254 Stage 0).
--
-- The LINEAR SUBSTRATE for references / rename: one whole-project walk that
-- turns the loader's dependency-ordered `(modId, path, decls)` list into two
-- binder-keyed hash maps —
--
--   defIndex : BinderKey -> Ref (List (uri, defLoc))         -- where it is defined
--   refIndex : BinderKey -> Ref (List (uri, useLoc))         -- everywhere it is used
--
-- The definition map holds a LIST, not a single entry, because one binder can have MANY def
-- sites: a multi-clause top-level function is N separate `DFunDef` decls that all
-- share one `mkKey mid nsVal n`, so `describe 0 = … / describe 1 = … / describe n
-- = …` contributes THREE clause heads under one key.  Holding only the last (what
-- a plain `hmSet` does) under-reports references and would let a rename orphan
-- every earlier clause under the OLD name — which still compiles, and silently
-- changes runtime behaviour (#964).  `defsOf` returns them all in source order.
-- The list is a SET of def sites, never a bag: `pushDef` refuses a (uri, span) it
-- already holds, so no key can ever yield the same location twice (see `pushDef`
-- for why a bag would corrupt source through a rename).
--
-- plus an `occIndex : uri -> Ref (List (useLoc, BinderKey))` so a click at a
-- (uri, line, col) resolves to a `BinderKey` by scanning ONLY the clicked file.
--
-- This module ships no tool wiring.  It builds the index and exposes the query API
-- `tools/lsp.mdk` and `tools/agent_symbols.mdk` call.
--
-- ── the whole correctness idea: MATCH BINDERS, NOT STRINGS ───────────────────
-- A `BinderKey` is derived from RESOLUTION, never from spelling.  It is a String
-- `"<definingModuleId>\t<namespace>\t<name>"` for a top-level / exported binder,
-- and `"<moduleId>\tlocal\t<name>\t<freshId>"` for a local (let / lambda param /
-- match-pattern binder).  Because the key carries the DEFINING module and a
-- per-binder fresh id, it is correct under:
--   * shadowing            — an inner `g` gets a distinct `local` key, so a use
--                            of the inner `g` never returns the top-level `g`;
--   * `import m as A`; A.f  — resolves through the alias to m's origin key;
--   * `import m.{f as g}`   — local `g` maps to m's origin key for `f`;
--   * re-export chains      — `pub import` threads the true origin key forward;
--   * same name, two modules— the module id prefix keeps them distinct;
--   * val/ty/ctor clash     — the namespace field separates them.
--
-- ── linearity (the HARD requirement) ────────────────────────────────────────
-- Build is O(N tokens × D), where D = the MAX LEXICAL NESTING DEPTH — i.e. linear
-- in project size under bounded nesting.  Every hash membership/lookup/insert is
-- O(1) amortized (NEVER a `List` used as a set/map) and every append is an O(1)
-- `Ref`-list push (NEVER `xs ++ [x]`).  The one NON-hash step is the innermost-
-- first scope-frame walk (`lookupScope`/`assocFind`): resolving a local occurrence
-- costs O(D), the lexical nesting depth of its site — bounded by nesting, NOT by
-- project size, exactly the bound `resolve.mdk`'s stamp walk lives with.
-- That walk IS `bump`-counted, so a regression that let a frame grow to O(project)
-- (e.g. one flat frame accumulating every binder) shows up in the ratio.  A
-- `usesOf` query is O(1)+O(#uses) and `defsOf` is O(1)+O(#def sites) (both reverse
-- their bucket once); `binderAt` is O(size of the clicked
-- file), never O(project).  `riOps` is graded N-vs-2N by
-- test/diff_compiler_references_scaling.sh (the alloc gate is BLIND to a
-- non-allocating scan-quadratic, so op-count is the discriminator).

import frontend.ast.{
  guardMissName,
  implIfaceLoc,
  patAnnotTys,
  variantName,
  Loc(..),
  Ty(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  GuardArm(..),
  FunClause(..),
  LetBind(..),
  Expr(..),
  UseMember(..),
  UsePath(..),
  useMemberLoc,
  useMemberOrigin,
  useMemberLocal,
  PropParam(..),
  MethodDefault(..),
  IfaceMethod(..),
  ImplMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
  ExternDecl(..),
  SiblingPair(..),
  FieldAssign(..),
  Constraint(..),
  Require(..),
  Super(..),
  DeriveRef(..),
  EffAtomTy(..),
  EffParamTy(..),
  KindAnn(..),
  Attr(..),
  ExternBind(..),
  OpPlace(..),
  Section(..),
}
import frontend.ast_walk.{childExprs}
import frontend.parser.{
  parseWithPositionsOpt,
  positionsDecls,
  DeclPos,
  Positions,
  declPosNameLoc,
  declPosChildLocs,
  declPosLine,
  declPosEndLine,
}
import driver.loader.{
  siblingPairsOf,
  loadProgramFilesLocatedCached,
  canonicalPathId,
}
import frontend.import_qualifier.{qualifierAliases}
import frontend.visibility.{
  carriedRows,
  explicitOverWild,
  importPathOf,
  useModId,
  useModuleIds,
  viewFor,
  isSubjectIn,
  ExportView(..),
}
import support.util.{zipL, startsWith, endsWith, splitOnChar}
import support.path.{joinPath}
import support.ordmap.{omEmpty, omFromNames, omHasKey}
import list.{drop, findMap, sort, take, unique}
import support.char.{isUpper}
import array.{get as arrayGet}
import hash_map.{
  HashMap,
  new as hmNew,
  get as hmGet,
  insertInPlace as hmSet,
  keys as hmKeys,
}
import string.{join}

-- ── namespaces + key formation ───────────────────────────────────────────────
-- separator: a TAB can appear in neither an identifier, a module id (dotted /
-- slashed path), nor a namespace tag, so `mkKey` is injective.
sep : String
sep = "\t"

export
nsVal : String
nsVal = "val"

export
nsTy : String
nsTy = "ty"

export
nsCtor : String
nsCtor = "ctor"

export
nsField : String
nsField = "field"

export
nsMethod : String
nsMethod = "method"

-- The INTERFACE namespace (#1044).  Deliberately separate from `nsTy`, and it is
-- NOT a "rarer namespace we hope does not collide" — it is the namespace the
-- LANGUAGE keeps interfaces in.  `resolve.mdk` carries `expInterfaces` as its own
-- field of `ModuleExports`, built directly from `DInterface` decls
-- ONLY, and `checkImplIface` admits an impl header solely on
-- `contains iface env.interfaces` — so `impl Foo P` where `Foo` is a `data` is
-- rejected outright ("Unknown interface: Foo"), verified on the binary.  A data
-- type therefore cannot be a legal impl header, and must not occupy this slot.
--
-- NO def site is ever recorded under this namespace: it exists only to carry an
-- interface's ORIGIN through useEnv/exports/re-exports.  An interface's own name
-- keeps its single `nsTy` def entry (that is the token `walkTy` occurrences and a
-- rename must edit); a second recorded binder at the same span would give
-- `binderAt` two answers for one click.
nsIface : String
nsIface = "iface"

export
nsEffect : String
nsEffect = "effect"

-- What a name that is no binder's use is filed under: a type variable, a segment of a
-- module path, a parameter's label in a type.  Its tokens are accounted for, and no
-- symbol is answered for them.
export
nsInert : String
nsInert = "inert"

inertKey : String
inertKey = mkKey "" nsInert ""

-- The scope slot of a name.  A value and an interface method are one kind of bare
-- name (docs/spec/SHADOW-SEMANTICS.md L1-L5), so they share a slot and the nearest
-- rung wins whichever of the two it declares.
scopeSlot : String -> String -> String
scopeSlot ns name = (if ns == nsMethod then nsVal else ns) ++ sep ++ name

-- a top-level / exported binder key.
export
mkKey : String -> String -> String -> String
mkKey modId ns name = modId ++ sep ++ ns ++ sep ++ name

-- an EXTERNAL (prelude / out-of-project / unresolved) fallback key.  Still keyed
-- by (ns, name) so uses of the SAME external name group under one key; carries no
-- def site of its own, which is exactly right for F1 intra-project scope.
--
-- One deliberate exception (#1002): an `impl` whose INTERFACE NAME does not
-- resolve records its method clause heads under `mkKey "?ext" nsMethod n`, which
-- is byte-identical to `extKey nsMethod n`.  Those heads are inside the project,
-- so reporting them is F1-correct.  Note this is reached only when the interface
-- itself is unresolvable — a broken program — NOT merely because the method name
-- was not imported; `ifaceModId` keys off the interface name the impl header
-- spells, which an impl always has in scope.  Two unknown interfaces sharing a
-- method name do merge here; that is the degenerate case, not the ordinary one.
export
extKey : String -> String -> String
extKey ns name = "?ext\{sep}\{ns}\{sep}\{name}"

-- ── the index + the build context ───────────────────────────────────────────
--   defs, refs, occ : see the module header
--   looseIn  : uri -> the uses the parse gives no position for (`LooseUse`)
--   declared : every top-level declaration site, newest first (`Declared`)
--   impls    : every `impl` and derived instance, newest first (`ImplSite`)
--   imports  : key -> the import members that name it
--   modules  : module id -> the ids it imports
--   aliases  : a type alias's key -> the key of the type at its head
--   renames  : key -> the other names `import m.{f as g}` gives it
--   spans    : uri -> the first and last line of each declaration, last first
public export data RefIndex = RefIndex {
  defs : HashMap String (Ref (List (String, Loc))),
  refs : HashMap String (Ref (List (String, Loc))),
  occ : HashMap String (Ref (List (Loc, String))),
  looseIn : HashMap String (Ref (List LooseUse)),
  declared : List Declared,
  impls : List ImplSite,
  imports : HashMap String (Ref (List (String, Loc))),
  modules : HashMap String (List String),
  aliases : HashMap String String,
  renames : HashMap String (List String),
  spans : HashMap String (Ref (List (Int, Int))),
  ops : Int,
}

-- A use whose name token the parse does not locate: a constraint head, a field
-- label.  [luName] is the name as written, without a
-- qualifier; [luFirst] and [luLast] are the 1-based lines of its declaration.  [luAt]
-- is set for a field label beside a variable of its name: the variable's token, which is
-- the label's too in the pun `{ x }` and not in `{ x = x }`.  [luBinder]
-- marks the binding site of a local, which a pattern read from an expression (a
-- lambda's parameter) does not locate.
public export data LooseUse = LooseUse {
  luKey : String,
  luName : String,
  luUri : String,
  luFirst : Int,
  luLast : Int,
  luAt : Option Loc,
  luBinder : Bool,
}

-- `FormSignature` is a value's type signature, apart from its clauses.
public export data DeclForm =
  | FormSignature
  | FormInterface
  | FormPlain
  deriving (Eq)

-- One declaration site of a top-level binder.  [dcOwner] is the type or interface
-- a constructor, field or method belongs to.  [dcExact] says [dcLoc] is the name's
-- own token rather than its declaration's name.
public export data Declared = Declared {
  dcKey : String,
  dcNs : String,
  dcName : String,
  dcModule : String,
  dcOwner : Option String,
  dcUri : String,
  dcLoc : Loc,
  dcExact : Bool,
  dcPublic : Bool,
  dcForm : DeclForm,
  dcFirst : Int,
  dcLast : Int,
}

-- One instance of an interface: an `impl`, or a type's `deriving` entry.
-- [isTypes] holds the key of each head type that names one, and [isMethods] the
-- method clause heads the `impl` writes.
public export data ImplSite = ImplSite {
  isIface : String,
  isTypes : List String,
  isUri : String,
  isLoc : Loc,
  isMethods : List (String, Loc),
  isDerived : Bool,
  isFirst : Int,
  isLast : Int,
}

-- Mutable build state threaded through the whole walk.
--   originOf : "<mid>\t<ns>\t<name>" -> originKey   (EXPORTED names, for imports)
--   modExp   : mid -> List (ns, localName, originKey)  (for wildcard enumeration)
--   privOrigin / modPriv : the same two tables for the NON-exported own names of a
--              module some test sibling is the sibling of; only that sibling's
--              imports read them (`viewFor sibs`)
--   sibs     : the graph's test sibling pairs, from `siblingPairsOf`
--   tyCtors  : a type's origin key -> its constructor names (for `T(..)` imports)
--   tyOrigins : `<mid>\tty\t<name>` -> the origin keys of the types a module declares or
--              re-exports under that name; its own, whose key is the slot, settles it
--   ifaceMethods : an interface's origin key -> its methods' names and origin keys
--   defSeen  : the def sites already recorded (see `pushDef`) — the O(1) dedup set
--   prelude  : the scope slots every module starts with (`fillPrelude`)
--   modLabels : mid -> (name, originKey) of each effect label it exports
--   recordCtors : the keys of the constructors with named fields
--   span     : the first and last line of the declaration being walked
--   opCnt    : total hash/push op count (the perf-gate signal)
--   fresh    : monotonic local-binder id source
--   scopeLog : the scope writes of the module being indexed, newest first (`scope`)
--   scopeReads : what the module being indexed asked of other modules' scope tables,
--     and was answered, newest first; kept only where `reader` is set
--   reader : the start of every key the module being indexed declares, or ""
-- The rest are `RefIndex`'s fields under construction.
data Ctx = Ctx {
  defs : HashMap String (Ref (List (String, Loc))),
  refs : HashMap String (Ref (List (String, Loc))),
  occ : HashMap String (Ref (List (Loc, String))),
  originOf : HashMap String String,
  modExp : HashMap String (List (String, String, String)),
  privOrigin : HashMap String String,
  modPriv : HashMap String (List (String, String, String)),
  sibs : List SiblingPair,
  tyCtors : HashMap String (List String),
  tyOrigins : HashMap String (List String),
  ifaceMethods : HashMap String (List (String, String)),
  defSeen : HashMap String Unit,
  prelude : HashMap String String,
  looseIn : HashMap String (Ref (List LooseUse)),
  declared : Ref (List Declared),
  impls : Ref (List ImplSite),
  imports : HashMap String (Ref (List (String, Loc))),
  modules : HashMap String (List String),
  aliases : HashMap String String,
  renames : HashMap String (List String),
  spans : HashMap String (Ref (List (Int, Int))),
  modLabels : HashMap String (List (String, String)),
  recordCtors : HashMap String Unit,
  span : Ref (Int, Int),
  opCnt : Ref Int,
  fresh : Ref Int,
  scopeLog : Ref (List ScopeWrite),
  scopeReads : Ref (List (ScopeRead, Answer)),
  reader : String,
}

-- One write to the tables a later module reads.  A module's writes, in order, are all
-- it gives the modules that import it: [Origin] and [Member] say whether the name is
-- one only its test sibling sees.
public export data ScopeWrite =
  | TypeCtors String (List String)
  | InterfaceMethods String (List (String, String))
  | RecordCtor String
  | EffectLabel String String String
  | TypeOrigin String String
  | Origin Bool String String
  | Member Bool String String String String

-- Make a scope write and keep it for the module being indexed.
scope : Ctx -> ScopeWrite -> Unit
scope ctx write =
  ctx.scopeLog := write :: !ctx.scopeLog
  applyScope ctx write

-- One question a module asks of the scope tables of the modules before it.  What it
-- records is a function of its text, the prelude's, and the answers to these.
public export data ScopeRead =
  | ReadOrigin Bool String
  | ReadMembers Bool String
  | ReadLabels String
  | ReadTypes String
  | ReadCtors String
  | ReadMethods String
  | ReadRecord String

public export data Answer =
  | GotKey (Option String)
  | GotRows (List (String, String, String))
  | GotPairs (List (String, String))
  | GotNames (List String)
  | GotFlag Bool
  deriving (Eq)

-- The answer the scope tables give [read] now.
answerNow : Ctx -> ScopeRead -> Answer
answerNow ctx (ReadOrigin hidden slot) =
  GotKey (hmGet slot (originTable ctx hidden))
answerNow ctx (ReadMembers hidden mid) =
  GotRows (optionOr [] (hmGet mid (memberTable ctx hidden)))
answerNow ctx (ReadLabels mid) =
  GotPairs (optionOr [] (hmGet mid ctx.modLabels))
answerNow ctx (ReadTypes slot) =
  GotNames (optionOr [] (hmGet slot ctx.tyOrigins))
answerNow ctx (ReadCtors key) = GotNames (optionOr [] (hmGet key ctx.tyCtors))
answerNow ctx (ReadMethods key) =
  GotPairs (optionOr [] (hmGet key ctx.ifaceMethods))
answerNow ctx (ReadRecord key) = GotFlag (isSome (hmGet key ctx.recordCtors))

originTable : Ctx -> Bool -> HashMap String String
originTable ctx hidden = if hidden then ctx.privOrigin else ctx.originOf

memberTable : Ctx -> Bool -> HashMap String (List (String, String, String))
memberTable ctx hidden = if hidden then ctx.modPriv else ctx.modExp

-- Keep a question and its answer for the module being indexed.
noteRead : Ctx -> ScopeRead -> Answer -> Unit
noteRead ctx read answer = ctx.scopeReads := (read, answer) :: !ctx.scopeReads

-- A table filed by a declaration's key is the module's own when the key is, and what
-- it holds then follows from the module's text.
elsewhere : Ctx -> String -> Bool
elsewhere ctx key = ctx.reader /= "" && not (startsWith ctx.reader key)

-- The origin key [slot] names: among a module's exports, or with [hidden] among the
-- names it keeps to itself.
originIn : Ctx -> Bool -> String -> Option String
originIn ctx hidden slot =
  let found = hmGetC ctx (originTable ctx hidden) slot
  if ctx.reader /= "" then noteRead ctx (ReadOrigin hidden slot) (GotKey found)
  found

-- Every name module [mid] exports, or with [hidden] keeps to itself.
membersIn : Ctx -> Bool -> String -> List (String, String, String)
membersIn ctx hidden mid =
  let rows = optionOr [] (hmGetC ctx (memberTable ctx hidden) mid)
  if ctx.reader /= "" then noteRead ctx (ReadMembers hidden mid) (GotRows rows)
  rows

labelsIn : Ctx -> String -> List (String, String)
labelsIn ctx mid =
  let labels = optionOr [] (hmGetC ctx ctx.modLabels mid)
  if ctx.reader /= "" then noteRead ctx (ReadLabels mid) (GotPairs labels)
  labels

typesIn : Ctx -> String -> List String
typesIn ctx slot =
  let keys = optionOr [] (hmGetC ctx ctx.tyOrigins slot)
  if ctx.reader /= "" then noteRead ctx (ReadTypes slot) (GotNames keys)
  keys

ctorsIn : Ctx -> String -> List String
ctorsIn ctx key =
  let ctors = optionOr [] (hmGetC ctx ctx.tyCtors key)
  if elsewhere ctx key then noteRead ctx (ReadCtors key) (GotNames ctors)
  ctors

methodsIn : Ctx -> String -> List (String, String)
methodsIn ctx key =
  let methods = optionOr [] (hmGetC ctx ctx.ifaceMethods key)
  if elsewhere ctx key then noteRead ctx (ReadMethods key) (GotPairs methods)
  methods

takesFields : Ctx -> String -> Bool
takesFields ctx key =
  let named = isSome (hmGetC ctx ctx.recordCtors key)
  if elsewhere ctx key then noteRead ctx (ReadRecord key) (GotFlag named)
  named

applyScope : Ctx -> ScopeWrite -> Unit
applyScope ctx (TypeCtors key ctors) = hmSetC ctx ctx.tyCtors key ctors
applyScope ctx (InterfaceMethods key methods) =
  hmSetC ctx ctx.ifaceMethods key methods
applyScope ctx (RecordCtor key) = hmSetC ctx ctx.recordCtors key ()
applyScope ctx (EffectLabel mid name key) =
  hmSetC
    ctx
    ctx.modLabels
    mid
    ((name, key) :: optionOr [] (hmGetC ctx ctx.modLabels mid))
applyScope ctx (TypeOrigin slot key) =
  hmSetC ctx ctx.tyOrigins slot (key :: optionOr [] (hmGet slot ctx.tyOrigins))
applyScope ctx (Origin hidden slot key) =
  hmSetC ctx (originTable ctx hidden) slot key
applyScope ctx (Member hidden mid ns name key) =
  let perMod = memberTable ctx hidden
  hmSetC ctx perMod mid ((ns, name, key) :: optionOr [] (hmGetC ctx perMod mid))

-- Per-module walk bundle: the shared Ctx plus this module's identity and env.
--   useEnv : scope slot -> BinderKey  (names in scope: own + imports)
--   aliasM : qualifier -> the modules it names (from `import S as A`, and the
--            qualifier any other import derives)
--   clash  : scope slot -> the further keys two imports of one rung bind it to
data W =
  W Ctx String String (HashMap String String) (HashMap String (List String)) (HashMap String (List String))

-- ── op-counting hash/ref primitives (NEVER a List-as-map; every op is O(1)) ──
bump : Ctx -> Unit
bump ctx = ctx.opCnt := !ctx.opCnt + 1

hmGetC : Ctx -> HashMap String v -> String -> Option v
hmGetC ctx m k =
  bump ctx
  hmGet k m

hmSetC : Ctx -> HashMap String v -> String -> v -> Unit
hmSetC ctx m k v =
  bump ctx
  hmSet k v m

nextFresh : Ctx -> Int
nextFresh ctx =
  ctx.fresh := !ctx.fresh + 1
  !ctx.fresh

-- ── small helpers ────────────────────────────────────────────────────────────
withUri : String -> Loc -> Loc
withUri uri (Loc _ a b c d) = Loc uri a b c d

dummyLoc : String -> Loc
dummyLoc uri = Loc uri 0 0 0 0

-- first char uppercase ⇒ a constructor / type name (Medaka lexical convention).
headIsUpper : String -> Bool
headIsUpper s = match arrayGet 0 (stringToChars s)
  Some c => isUpper c
  None => False

-- names bound by a pattern, each paired with its OWN name-token `Loc` (§9.4) so a
-- param/local binder records at its own token, not the enclosing decl's loc.
-- `PVar`/`PAs` carry a real binder token from the parser; a punned record field
-- (`RecPatField name l None`) now carries the field-name token `Loc` too (#913
-- Inc 2b), so the `fb` (fallback) Loc is used only for compiler-synthetic binders.
patBinders : Loc -> Pat -> List (String, Loc)
patBinders _ (PVar x l _) = if x == guardMissName then [] else [(x, l)]
patBinders _ PWild = []
patBinders _ (PLit _) = []
patBinders fb (PCon _ _ ps) = flatMap (patBinders fb) ps
patBinders fb (PCons a b) = patBinders fb a ++ patBinders fb b
patBinders fb (PTuple ps) = flatMap (patBinders fb) ps
patBinders fb (PList ps) = flatMap (patBinders fb) ps
patBinders fb (PAs x l _ p) = (x, l) :: patBinders fb p
patBinders fb (POr ps) = flatMap (patBinders fb) ps
patBinders _ (PRng _ _ _) = []
patBinders fb (PRec _ _ fields _) = flatMap (recFieldBinders fb) fields
patBinders fb (PAnn p _ | PLoc _ p) = patBinders fb p

recFieldBinders : Loc -> RecPatField -> List (String, Loc)
recFieldBinders _ (RecPatField name l _ None) = [(name, l)]
recFieldBinders fb (RecPatField _ _ _ (Some p)) = patBinders fb p

-- a `let` group's binder with its first clause's name token; [loc] stands in for a
-- binding a tool synthesised.
letBindSite : Loc -> LetBind -> (String, Loc)
letBindSite loc (LetBind n _ site _) = (n, realLocOr loc site)

realLocOr : Loc -> Loc -> Loc
realLocOr fb (l@(Loc _ line _ _ _)) = if line > 0 then l else fb

-- the token of [name], [len] codepoints long, that ends where [loc] does.
endToken : String -> Loc -> Loc
endToken name (Loc uri _ _ el ec) = Loc uri el (ec - stringLength name) el ec

-- the last segment of the possibly dotted [name] written at the start of [loc].
headToken : String -> Loc -> Loc
headToken name (Loc uri sl sc _ _) =
  let end = sc + stringLength name
  Loc uri sl (end - stringLength (lastSegment name)) sl end

lastSegment : String -> String
lastSegment name = match splitLastL (splitOnChar '.' name)
  Some (_, bare) => bare
  None => name

-- innermost-first scope lookup (shadowing: first frame wins).  Every frame hop
-- and every element comparison is `bump`ed, so the frame-stack walk (an O(nesting
-- depth) cost, NOT O(project)) IS counted in `riOps` — a deep sequential-`let`
-- chain that pushed one frame per binder shows up in the scaling ratio.
lookupScope : Ctx -> String -> List (List (String, String)) -> Option String
lookupScope ctx n xs0 = go xs0
  where
    go [] = None
    go (frame :: rest) =
      bump ctx
      match assocFind ctx n frame
        Some k => Some k
        None => go rest

assocFind : Ctx -> String -> List (String, String) -> Option String
assocFind ctx n xs0 = go xs0
  where
    go [] = None
    go ((k, v) :: rest) =
      bump ctx
      if k == n then Some v else go rest

-- ── record: def site, use site, occurrence ──────────────────────────────────
recordDef : Ctx -> String -> String -> Loc -> Unit
recordDef ctx key uri loc =
  pushDef ctx key uri loc
  pushOcc ctx uri loc key

recordRef : Ctx -> String -> String -> Loc -> Unit
recordRef ctx key uri loc =
  pushRef ctx key uri loc
  pushOcc ctx uri loc key

-- a use of [key], written [name], whose token the parse does not locate.
recordLoose : W -> String -> String -> Unit
recordLoose w key name = pushLoose w key name None False

pushLoose : W -> String -> String -> Option Loc -> Bool -> Unit
pushLoose (W ctx _ uri _ _ _) key name at isBinder =
  let (first, last) = !ctx.span
  let use = LooseUse {
    luKey = key,
    luName = lastSegment name,
    luUri = uri,
    luFirst = first,
    luLast = last,
    luAt = at,
    luBinder = isBinder,
  }
  pushRow ctx ctx.looseIn uri use

-- a name that is written and names no binder.
recordInert : W -> String -> Unit
recordInert w name = pushLoose w inertKey name None False

pushRow : Ctx -> HashMap String (Ref (List a)) -> String -> a -> Unit
pushRow ctx m k row = match hmGetC ctx m k
  Some r =>
    bump ctx
    r := row :: !r
  None => hmSetC ctx m k (Ref [row])

-- a use of the name [name] of namespace [ns] at [loc].  When two imports of one rung
-- bind the name, the position names each of them.
recordUse : W -> String -> String -> Loc -> Unit
recordUse w ns name loc =
  recordRef (ctxOf w) (resolveIn w ns name) (uriOf w) loc
  recordClash w ns name loc

recordClash : W -> String -> String -> Loc -> Unit
recordClash (w@(W ctx _ uri _ _ _)) ns name loc =
  each (pushOcc ctx uri loc) (clashKeys w ns name)

-- the keys besides `resolveIn`'s that [name] is bound to.
clashKeys : W -> String -> String -> List String
clashKeys (w@(W ctx _ _ _ _ clash)) ns name =
  match splitLastL (splitOnChar '.' name)
    Some ([q], bare) => drop 1 (qualifiedKeys w [ns] q bare)
    _ => optionOr [] (hmGetC ctx clash (scopeSlot ns name))

-- ACCUMULATE, never last-write-wins (#964): a multi-clause top-level fn records
-- one def per clause head under the SAME key, and dropping all but the last is a
-- silent-wrongness bug (see the module header).  Same O(1) `Ref`-list push shape
-- as `pushRef`/`pushOcc` — newest-first, reversed to source order on read, so N
-- clause heads cost O(N) to record, never O(N²).
--
-- ...but NEVER the SAME (uri, span) twice.  `defsOfDecl` records one def per
-- record FIELD PER VARIANT — all at the enclosing `data` decl's own name `Loc`,
-- all under one `mkKey mid nsField fn` with no variant discriminator — so
-- `data T = A { x : Int } | B { x : Int }` records `x` twice at byte-identical
-- spans (`frontend/ast.mdk`'s own `Decl` does this for `pub` and `methods`, shared
-- by its `DInterface` and `DImpl` variants).  A plain `hmSet` was idempotent under
-- that; an unconditional append is not.  Two edits over an IDENTICAL range in one
-- LSP `WorkspaceEdit` is rejected by strict clients and DOUBLE-APPLIED by lenient
-- ones (labellabel) — the exact silent source corruption #964 exists to close.
-- Dedup HERE rather than in one consumer, so "no key ever holds the same def site
-- twice" is a property of the index itself and every caller inherits it.
--
-- (uri, span) is precisely the observable identity: `defsOf`'s tuple, the dump's
-- `showUL`, and the location JSON's `{uri, range}` all project to exactly that, and
-- a `Loc`'s embedded uri is always the same `uri` it is recorded under — every
-- `recordDef` call site passes `withUri uri …`.
--
-- The membership test is an O(1) hash probe on that identity, NOT a scan of the
-- key's own def list: a List-as-a-set would be O(#defs-per-key²) and INVISIBLE to
-- the N-vs-2N scaling ratio (doubling a project doubles MODULES, not clause heads
-- per binder), i.e. exactly the shape compiler/AGENTS.md's ONE RULE bans.
pushDef : Ctx -> String -> String -> Loc -> Unit
pushDef ctx key uri loc =
  let site = defSiteId key uri loc
  match hmGetC ctx ctx.defSeen site
    Some _ => ()
    None =>
      hmSetC ctx ctx.defSeen site ()
      pushDefFresh ctx key uri loc

pushDefFresh : Ctx -> String -> String -> Loc -> Unit
pushDefFresh ctx key uri loc = match hmGetC ctx ctx.defs key
  Some r =>
    bump ctx
    r := (uri, loc) :: !r
  None => hmSetC ctx ctx.defs key (Ref [(uri, loc)])

-- The identity of a def SITE: its binder key plus its exact (uri, span).  Joined
-- on `sep` (TAB), which separates cleanly for every identifier, namespace tag and
-- integer here.  A `uri` (or the module id inside `key`) is a filesystem path and
-- CAN in principle contain a TAB, so this is injective for every path that does
-- not — the same bound `mkKey` already lives with, and a collision would need two
-- def sites whose TAB-containing paths re-split identically.  Pre-existing parity,
-- not a new assumption; if `mkKey` ever gains a stricter separator, this follows.
defSiteId : String -> String -> Loc -> String
defSiteId key uri (Loc _ sl sc el ec) =
  "\{key}\{sep}\{uri}\{sep}\{intToString sl}\{sep}\{intToString sc}\{sep}\{intToString el}\{sep}\{intToString ec}"

pushRef : Ctx -> String -> String -> Loc -> Unit
pushRef ctx key uri loc = match hmGetC ctx ctx.refs key
  Some r =>
    bump ctx
    r := (uri, loc) :: !r
  None => hmSetC ctx ctx.refs key (Ref [(uri, loc)])

pushOcc : Ctx -> String -> Loc -> String -> Unit
pushOcc ctx uri loc key = match hmGetC ctx ctx.occ uri
  Some r =>
    bump ctx
    r := (loc, key) :: !r
  None => hmSetC ctx ctx.occ uri (Ref [(loc, key)])

-- ── occurrence resolution (the shadow-correct core) ──────────────────────────
-- A lower-case occurrence is a local, a value, or an interface-method call
-- (pre-marker, `map`/`==`/`compare`/a user `interface` method are all plain
-- `EVar`s).  A local is read off the scope frames (`lookupScope`) before any of this.
-- A method's scope slot is a value's (`scopeSlot`), and its key keeps the `nsMethod`
-- namespace, so a call joins the method's definition.
--
-- The key a module-level [name] of namespace [ns] denotes in this module, a dotted
-- `A.name` through the modules `A` names.
resolveIn : W -> String -> String -> String
resolveIn w ns name = optionOrElse (_ => extKey ns name) (lookupIn w ns name)

lookupIn : W -> String -> String -> Option String
lookupIn (w@(W ctx _ _ useEnv _ _)) ns name =
  match splitLastL (splitOnChar '.' name)
    Some ([q], bare) => qualifiedKey w [ns] q bare
    _ => match hmGetC ctx useEnv (scopeSlot ns name)
      Some k => Some k
      None => hmGetC ctx ctx.prelude (scopeSlot ns name)

-- The key of [bare] in the first module [q] names that exports it, in any of [nss].
qualifiedKey : W -> List String -> String -> String -> Option String
qualifiedKey w nss q bare = match qualifiedKeys w nss q bare
  key :: _ => Some key
  [] => None

-- The keys of [bare] in the modules [q] names, each once: two imports may share an
-- alias, and a name both modules declare is ambiguous.
qualifiedKeys : W -> List String -> String -> String -> List String
qualifiedKeys (W ctx me _ _ aliasM _) nss q bare =
  let keyIn m = findMap (ns => originFor ctx me m ns bare) nss
  -- Bound: the modules one qualifier names, which is one but for a shared alias.
  -- lint-disable-next-line rule-list-as-set
  unique (filterMap keyIn (optionOr [] (hmGetC ctx aliasM q)))

-- An impl header's interface name → its ORIGIN key, resolved in the INTERFACE
-- namespace (#1044).  See `nsIface` for why this namespace and not `nsTy`.
resolveIface : W -> String -> String
resolveIface w name = resolveIn w nsIface name

-- The defining-module id of an impl's INTERFACE, for keying its method heads
-- (#1002).  Derived from the interface NAME the impl header itself spells —
-- `impl Alpha P where …` names `Alpha` right there — NOT from a `useEnv` lookup
-- of the bare METHOD name.
--
-- Why the method name cannot be the handle: `useEnv` has exactly one slot per
-- `method<TAB><name>` and carries NO interface identity, so two interfaces that
-- both declare `tag` share that slot.  Keying off it made every `impl Beta Q`
-- head land on `Alpha`'s key — a *confidently wrong* attribution, strictly worse
-- than the omission it replaced: references on `Alpha.tag` would return Beta's
-- impl head and a rename would edit it, orphaning Beta's own method.  That is the
-- #1002 failure mode re-created one dimension over.  It also failed the ordinary
-- spelling: writing an impl does NOT require importing the method name (only the
-- interface), and with `import a.{Alpha}` alone the `nsMethod` lookup missed and
-- every impl in the file collapsed onto one `?ext` key.
--
-- The interface name resolves through `nsIface` — the namespace the LANGUAGE
-- keeps interfaces in — so it works under selective import, `as`-alias and
-- re-export chains (all threaded for `nsIface` by the import pass and `reExportRows`), and it
-- needs no import of the method name at all.  `resolveIface` yields
-- `<mid>\t<ns>\t<name>`; the mid is its first component, and it is exactly the mid
-- `memberDef` used when the interface's own declaration was recorded, so heads
-- join their declaration.
--
-- `nsTy` would not do: it holds one slot per
-- name shared by every `data`/`newtype`/`alias`/`interface`, so
-- an imported `data Foo` would take the slot of an imported `interface Foo` and file
-- the head under a method that does not exist.  A `data` cannot enter `nsIface`, because `defsOfDecl` only ever emits an `nsIface` env
-- entry from a `DInterface`, mirroring resolve's `expInterfaces`.
--
-- Two distinct interfaces with the same name imported into one module share the slot.
-- `env.interfaces` in resolve is a list of names too, so `impl Foo P` is ambiguous in
-- the source itself.
--
-- Unresolvable interface (a genuinely broken program) → `?ext`, and
-- `mkKey "?ext" nsMethod n` is byte-identical to `extKey nsMethod n`, so the
-- fallback stays consistent with how a method USE of an unknown name is keyed.
-- Two unknown interfaces sharing a method name still merge there; that is the
-- degenerate case, not the ordinary one.
--
-- Cost: ONE `resolveIface` + one split per `impl` DECL (not per method), so this
-- is O(1) per impl with a short-key constant, never per token.
ifaceModId : W -> String -> String
ifaceModId w ifaceName = keyModId (resolveIface w ifaceName)

-- First component of a BinderKey (`<mid>\t<ns>\t<name>`).  `sep` is that TAB.
keyModId : String -> String
keyModId k = match splitOnChar '\t' k
  mid :: _ => mid
  [] => k

-- ── the expression walk (mirrors resolve.mdk stampExpr's frame-stack shape) ──
-- `curLoc` is the location of the nearest enclosing `ELoc` wrapper — the parser
-- wraps every atom (incl. every `EVar`) in one, so a leaf `EVar`/`ECon` sees its
-- own precise span here.
-- An arm is written out only for a node that names a binder, a constructor, a
-- field or a type, or whose children see different scopes; every other node
-- passes its scope unchanged to each of its `childExprs`.
walkExpr : W -> List (List (String, String)) -> Loc -> Expr -> Unit
walkExpr w scope _ (ELoc l e) = walkExpr w scope (locWithUriOf w l) e
walkExpr w scope _ (EDoOrigin l e) = walkExpr w scope (locWithUriOf w l) e
walkExpr _ _ _ (EVar "_") = ()
walkExpr w scope curLoc (EVar n)
  | headIsUpper n =
    recordUse w (upperNamespace w n) n (endToken (lastSegment n) curLoc)
  | otherwise = match lookupScope (ctxOf w) n scope
    Some key => recordRef (ctxOf w) key (uriOf w) curLoc
    None => recordUse w nsVal n curLoc
walkExpr w scope curLoc (ELam pats body) =
  each (walkPat w curLoc) pats
  let frame = mkNamedFrame w (flatMap (patBinders curLoc) pats)
  walkExpr w (frame :: scope) curLoc body
walkExpr w scope curLoc (ELet _ isRec pat e1 e2) =
  walkPat w curLoc pat
  let frame = mkNamedFrame w (patBinders curLoc pat)
  let scope1 = if isRec then frame :: scope else scope
  walkExpr w scope1 curLoc e1
  walkExpr w (frame :: scope) curLoc e2
walkExpr w scope curLoc (ELetGroup binds body) =
  let frame = mkNamedFrame w (map (letBindSite curLoc) binds)
  let scope1 = frame :: scope
  walkBinds w scope1 curLoc binds
  walkExpr w scope1 curLoc body
walkExpr w scope curLoc (EMatch e0 arms) =
  walkExpr w scope curLoc e0
  walkArms w scope curLoc arms
walkExpr w scope curLoc (EFieldAccess e0 f _) =
  walkFieldAccess w scope curLoc e0 f
walkExpr w scope curLoc (EAnnot e0 t) =
  walkTy w curLoc t
  walkExpr w scope curLoc e0
walkExpr w scope curLoc (EHeadAnnot e0 t) =
  walkTy w curLoc t
  walkExpr w scope curLoc e0
walkExpr w scope curLoc (EBlock stmts) = walkStmts w scope curLoc stmts
walkExpr w scope curLoc (EDo _ stmts) = walkStmts w scope curLoc stmts
walkExpr w scope curLoc (EGuards arms) = walkGuardArms w scope curLoc arms
walkExpr w scope curLoc (ERecordCreate name _ fs) =
  recordUse w nsCtor name (headToken name curLoc)
  walkFields w scope curLoc fs
walkExpr w scope curLoc (ERecordUpdate e0 fs _) =
  walkExpr w scope curLoc e0
  walkFields w scope curLoc fs
walkExpr w scope curLoc (EVariantUpdate con _ e0 fs) =
  recordUse w nsCtor con (headToken con curLoc)
  walkExpr w scope curLoc e0
  walkFields w scope curLoc fs
walkExpr w scope curLoc (e@(EMapLit name _)) =
  recordUse w nsTy name (headToken name curLoc)
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc (ESetLit name es) =
  if isRecordBrace w name es then
    recordUse w nsCtor name (headToken name curLoc)
    each (recordPunLabel w) es
  else
    recordUse w nsTy name (headToken name curLoc)
  walkEach w scope curLoc es
walkExpr w scope curLoc (EAsPat x e0) =
  recordInert w x
  walkExpr w scope curLoc e0
walkExpr w scope curLoc (e@(EBinOp op _ _ (OpPlace at _))) =
  recordOperator w (binaryKey op) at
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc (e@(EUnOp op _ (OpPlace at _))) =
  recordOperator w (unaryKey op) at
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc (e@(ESection s)) =
  recordSection w s
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc e = walkEach w scope curLoc (childExprs e)

recordSection : W -> Section -> Unit
recordSection w (SecBare op at | SecRight op _ at | SecLeft _ op at) =
  recordOperator w (binaryKey op) at

-- The key an operator's uses have.  They are filed apart from the uses of the method it
-- calls, which write a name a rename may replace, and are no occurrence of a binder.
export
binaryKey : String -> String
binaryKey op = mkKey "?op" "binary" op

export
unaryKey : String -> String
unaryKey op = mkKey "?op" "unary" op

recordOperator : W -> String -> Loc -> Unit
recordOperator w key at = pushRef (ctxOf w) key (uriOf w) at

-- A capitalized value is a constructor, or an `extern` so spelled (`Ref`).
upperNamespace : W -> String -> String
upperNamespace w n =
  if isNone (lookupIn w nsCtor n) && isSome (lookupIn w nsVal n) then
    nsVal
  else
    nsCtor

-- `C { a, b }` parses as a set literal; it builds a record when `C` is a constructor
-- with named fields, as `desugar.mdk`'s `rewriteRecordPun` decides.
isRecordBrace : W -> String -> List Expr -> Bool
isRecordBrace w name es =
  not (isEmpty es)
    && all isNameExpr es
    && option' False (takesFields (ctxOf w)) (lookupIn w nsCtor name)

option' : b -> (a -> b) -> Option a -> b
option' fallback f x = optionOr fallback (map f x)

isNameExpr : Expr -> Bool
isNameExpr e = isSome (nameExpr e)

-- the name [e] is, with its token.
nameExpr : Expr -> Option (String, Loc)
nameExpr (ELoc loc (EVar x)) = Some (x, loc)
nameExpr (ELoc _ e) = nameExpr e
nameExpr (EDoOrigin _ e) = nameExpr e
-- Bound: every other expression is no bare name.
-- lint-disable-next-line rule-walker-wildcard
nameExpr _ = None

recordPunLabel : W -> Expr -> Unit
recordPunLabel w e = match nameExpr e
  Some (f, loc) =>
    pushLoose w (resolveIn w nsField f) f (Some (locWithUriOf w loc)) False
  None => ()

-- alias-qualified `A.f` vs a genuine record field access `record.field`.  The parse
-- wraps the base in a span and the access itself in none, so the name's own token is
-- measured from the end of the base.
walkFieldAccess : W ->
  List (List (String, String)) ->
  Loc ->
  Expr ->
  String ->
  Unit
walkFieldAccess w scope curLoc e0 f = match qualifierOf w (peelLoc e0)
  Some q => match qualifiedKeys w [nsVal, nsMethod] q f
    [] => recordMember w (extKey nsVal f) f (exprEnd e0)
    key :: others =>
      recordMember w key f (exprEnd e0)
      match memberToken w f (exprEnd e0)
        Some loc => each (pushOcc (ctxOf w) (uriOf w) loc) others
        None => ()
  None =>
    recordMember w (resolveIn w nsField f) f (exprEnd e0)
    walkExpr w scope curLoc e0

recordMember : W -> String -> String -> Option (Int, Int) -> Unit
recordMember w key f end = match memberToken w f end
  None => recordLoose w key f
  Some loc => recordRef (ctxOf w) key (uriOf w) loc

memberToken : W -> String -> Option (Int, Int) -> Option Loc
memberToken w f end =
  map
    ((line, col) =>
      Loc (uriOf w) line (col + 1) line (col + 1 + stringLength f))
    end

-- where [e]'s source ends, when a span in it says so.
exprEnd : Expr -> Option (Int, Int)
exprEnd (ELoc (Loc _ _ _ el ec) _) = Some (el, ec)
exprEnd (EFieldAccess e f _) =
  map ((line, col) => (line, col + 1 + stringLength f)) (exprEnd e)
-- Bound: a record expression whose end no span states makes the field a loose use.
-- lint-disable-next-line rule-walker-wildcard
exprEnd _ = None

qualifierOf : W -> Expr -> Option String
qualifierOf _ (EVar a) = if headIsUpper a then Some a else None
qualifierOf _ _ = None

peelLoc : Expr -> Expr
peelLoc (ELoc _ e) = peelLoc e
peelLoc (EDoOrigin _ e) = peelLoc e
peelLoc e = e

walkEach : W -> List (List (String, String)) -> Loc -> List Expr -> Unit
walkEach w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go (e :: rest) =
      walkExpr w scope curLoc e
      go rest

walkFields : W ->
  List (List (String, String)) ->
  Loc ->
  List FieldAssign ->
  Unit
walkFields w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((FieldAssign f e) :: rest) =
      match (nameExpr e, e)
        (Some (x, _), _) if x == f =>
          recordPunLabel w e
          walkExpr w scope curLoc e
        -- `a.b = v` parses as `a = { base.a | b = v }`, which writes no access: one
        -- that is written has its place
        (_, ERecordUpdate (EFieldAccess _ _ _) inner _) =>
          recordLoose w (resolveIn w nsField f) f
          go inner
        _ =>
          recordLoose w (resolveIn w nsField f) f
          walkExpr w scope curLoc e
      go rest

walkStmts : W -> List (List (String, String)) -> Loc -> List DoStmt -> Unit
walkStmts w scope0 curLoc xs0 = go scope0 xs0
  where
    go _ [] = ()
    go scope ((DoExpr e) :: rest) =
      walkExpr w scope curLoc e
      go scope rest
    -- `x : t <- e` parses as a bind of `x` and a `let` of it at type `t`.
    go scope ((DoBind (PVar x _ _) e) :: (DoLet False False (pat@(PVar y _ _)) (EAnnot (EVar z) ty) _) :: rest)
      | x == y && x == z =
        walkExpr w scope curLoc e
        walkTy w curLoc ty
        go (mkNamedFrame w (patBinders curLoc pat) :: scope) rest
    go scope ((DoBind p e) :: rest) =
      walkPat w curLoc p
      walkExpr w scope curLoc e
      let frame = mkNamedFrame w (patBinders curLoc p)
      go (frame :: scope) rest
    go scope ((DoLet _ isRec p e _) :: rest) =
      walkPat w curLoc p
      let frame = mkNamedFrame w (patBinders curLoc p)
      let rhsScope = if isRec then frame :: scope else scope
      walkExpr w rhsScope curLoc e
      go (frame :: scope) rest
    go scope ((DoAssign x e) :: rest) =
      recordLoose w (localOrValue w scope x) x
      walkExpr w scope curLoc e
      go scope rest

localOrValue : W -> List (List (String, String)) -> String -> String
localOrValue w scope n =
  optionOrElse (_ => resolveIn w nsVal n) (lookupScope (ctxOf w) n scope)

walkArms : W -> List (List (String, String)) -> Loc -> List Arm -> Unit
walkArms w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((Arm pat gs body) :: rest) =
      walkPat w curLoc pat
      let frame = mkNamedFrame w (patBinders curLoc pat)
      let scope1 = frame :: scope
      let scope2 = walkGuards w scope1 curLoc gs
      walkExpr w scope2 curLoc body
      go rest

walkGuardArms : W ->
  List (List (String, String)) ->
  Loc ->
  List GuardArm ->
  Unit
walkGuardArms w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((GuardArm gs body) :: rest) =
      let scope2 = walkGuards w scope curLoc gs
      walkExpr w scope2 curLoc body
      go rest

-- a guard list threads scope (a `Pat <- e` bind adds binders for later guards).
walkGuards : W ->
  List (List (String, String)) ->
  Loc ->
  List Guard ->
  List (List (String, String))
walkGuards w scope0 curLoc xs0 = go scope0 xs0
  where
    go scope [] = scope
    go scope ((GBool e) :: rest) =
      walkExpr w scope curLoc e
      go scope rest
    go scope ((GBind p e) :: rest) =
      walkPat w curLoc p
      walkExpr w scope curLoc e
      let frame = mkNamedFrame w (patBinders curLoc p)
      go (frame :: scope) rest

walkBinds : W -> List (List (String, String)) -> Loc -> List LetBind -> Unit
walkBinds w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((LetBind n clauses _ _) :: rest) =
      recordLaterHeads w scope n clauses
      walkClauses w scope curLoc clauses
      go rest

-- the name token of each clause after the first, which `LetBind` does not locate.
recordLaterHeads : W ->
  List (List (String, String)) ->
  String ->
  List FunClause ->
  Unit
recordLaterHeads _ _ _ [] = ()
recordLaterHeads w scope n (_ :: later) =
  let key = localOrValue w scope n
  each (_ => recordLoose w key n) later

walkClauses : W -> List (List (String, String)) -> Loc -> List FunClause -> Unit
walkClauses w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((FunClause pats body) :: rest) =
      each (walkPat w curLoc) pats
      let frame = mkNamedFrame w (flatMap (patBinders curLoc) pats)
      walkExpr w (frame :: scope) curLoc body
      go rest

-- A pattern's written types, constructors and field labels.
walkPat : W -> Loc -> Pat -> Unit
walkPat w curLoc p =
  each (walkTy w curLoc) (patAnnotTys p)
  walkPatNames w p

walkPatNames : W -> Pat -> Unit
walkPatNames _ (PVar _ _ _) = ()
walkPatNames _ PWild = ()
walkPatNames _ (PLit _) = ()
walkPatNames _ (PRng _ _ _) = ()
walkPatNames w (PCon c _ ps) =
  recordLoose w (resolveIn w nsCtor c) c
  each (walkPatNames w) ps
walkPatNames w (PCons a b) =
  walkPatNames w a
  walkPatNames w b
walkPatNames w (PTuple ps) = each (walkPatNames w) ps
walkPatNames w (PList ps) = each (walkPatNames w) ps
walkPatNames w (POr ps) = each (walkPatNames w) ps
walkPatNames w (PAs _ _ _ p) = walkPatNames w p
walkPatNames w (PAnn p _) = walkPatNames w p
walkPatNames w (PLoc l (PCon c _ ps)) =
  recordPatHead w l c
  each (walkPatNames w) ps
walkPatNames w (PLoc l (PRec c _ fields _)) =
  recordPatHead w l c
  each (walkFieldPat w) fields
walkPatNames w (PLoc _ p) = walkPatNames w p
walkPatNames w (PRec c _ fields _) =
  recordLoose w (resolveIn w nsCtor c) c
  each (walkFieldPat w) fields

-- A constructor at the head of a pattern, whose place is that of its name.
recordPatHead : W -> Loc -> String -> Unit
recordPatHead w loc c =
  recordUse w nsCtor c (endToken (lastSegment c) (locWithUriOf w loc))

-- A punned field `{ x }` is one token for the field and the local it binds.  The
-- position answers for the local, so the field's use is a loose one that says where.
walkFieldPat : W -> RecPatField -> Unit
walkFieldPat w (RecPatField f loc _ pat) =
  let key = resolveIn w nsField f
  let token = locWithUriOf w (headToken f loc)
  let known = startLineOf loc > 0
  match pat
    None => pushLoose w key f (if known then Some token else None) False
    Some p =>
      if known then
        recordRef (ctxOf w) key (uriOf w) token
      else
        recordLoose w key f
      walkPatNames w p

startLineOf : Loc -> Int
startLineOf (Loc _ line _ _ _) = line

-- ── type walk (TyCon carries its OWN Option Loc — no curLoc threading needed) ─
walkTy : W -> Loc -> Ty -> Unit
walkTy w curLoc x0 = go x0
  where
    -- `(,)` is written with no name
    go (TyCon { tyConName = name, tyConLoc = mloc }) = match mloc
      _ if isTupleHead name => ()
      Some l =>
        recordUse w nsTy name (endToken (lastSegment name) (locWithUriOf w l))
      None => recordLoose w (resolveIn w nsTy name) name
    go (TyVar a) = recordInert w a
    go (TyApp a b) =
      go a
      go b
    go (TyFun a b) =
      go a
      go b
    go (TyTuple ts) = walkTys w curLoc ts
    go (TyEffect atoms tails t) =
      each (walkEffect w) atoms
      each (recordInert w) tails
      go t
    go (TyConstrained cs t) =
      each
        (c =>
          recordIfaceMention w c.constraintHead
          walkTys w curLoc c.constraintArgs)
        cs
      go t
    go (TyNamed label t domain) =
      recordInert w label
      each (walkEffect w) (toList domain)
      go t
    go (TyQual t terms _) =
      each (walkTerm w) terms
      go t
    go (TyRow atoms tails _) =
      each (walkEffect w) atoms
      each (recordInert w) tails
    go (TyAuth terms _) = each (walkTerm w) terms

isTupleHead : String -> Bool
isTupleHead name = startsWith "__tuple" name

walkEffect : W -> EffAtomTy -> Unit
walkEffect w (EffAtomTy { eatLabel, eatLoc, eatParam, ... }) =
  match eatLoc
    None => recordLoose w (resolveIn w nsEffect eatLabel) eatLabel
    Some l =>
      recordUse w nsEffect eatLabel (headToken eatLabel (locWithUriOf w l))
  walkTerm w eatParam

-- The names an effect's parameter is written with: an argument's label, or an axis.
walkTerm : W -> EffParamTy -> Unit
walkTerm _ (EPTop | EPLit _ | EPSet _) = ()
walkTerm w (EPIn l _ _) = recordLoose w (resolveIn w nsEffect l) l
walkTerm w (EPName n) = recordInert w n
walkTerm w (EPProduct axes) =
  each
    ((axis, value) =>
      recordInert w axis
      walkTerm w value)
    axes

-- A declaration's type parameters, with the kinds written on them.
walkTyParams : W -> List String -> List (Option KindAnn) -> Unit
walkTyParams w names kinds =
  each (recordInert w) names
  each (walkKind w) (flatMap toList kinds)

walkKind : W -> KindAnn -> Unit
walkKind w KindType = recordInert w "Type"
walkKind w KindEffect = recordInert w "Effect"
walkKind w (KindAuthority label _ _ loc) =
  recordInert w "Authority"
  match loc
    Some l => recordUse w nsEffect label (endToken label (locWithUriOf w l))
    None => recordLoose w (resolveIn w nsEffect label) label
walkKind w (KindArrow a b) =
  walkKind w a
  walkKind w b

-- an interface named by a constraint, a `requires` or a superinterface.
recordIfaceMention : W -> String -> Unit
recordIfaceMention w name =
  recordLoose w (ifaceTyKey (resolveIface w name)) name

walkTys : W -> Loc -> List Ty -> Unit
walkTys w curLoc xs0 = go xs0
  where
    go [] = ()
    go (t :: rest) =
      walkTy w curLoc t
      go rest

-- ── local binder frames (each name → a fresh, shadow-distinct key) ───────────
-- Each binder records its DEF at its OWN name-token `Loc` (from `patBinders`), so
-- a fn-name / decl-name click no longer `locContains`-matches a param/local (§9.4).
-- The alternatives of an or-pattern each bind the same name, so a name met again
-- in one frame is another site of the binder already minted, not a new binder.
mkNamedFrame : W -> List (String, Loc) -> List (String, String)
mkNamedFrame w binds = mkNamedFrameGo w [] binds

mkNamedFrameGo : W ->
  List (String, String) ->
  List (String, Loc) ->
  List (String, String)
mkNamedFrameGo _ acc [] = reverseList acc
-- Bound: `acc` holds the distinct binder names of one binding group: a clause's parameter patterns, a let group's binders, or a property's parameters.
-- lint-disable-next-line rule-list-as-set
mkNamedFrameGo w acc ((n, l) :: rest) = match assocFind (ctxOf w) n acc
  Some key =>
    recordLocal w key n l
    mkNamedFrameGo w acc rest
  None => mkNamedFrameGo w (mkOneLocal w n l :: acc) rest

recordLocal : W -> String -> String -> Loc -> Unit
recordLocal (w@(W ctx _ uri _ _ _)) key name loc =
  if startLineOf loc > 0 then
    recordDef ctx key uri (withUri uri loc)
  else
    pushDef ctx key uri (withUri uri loc)
    pushLoose w key name None True

mkOneLocal : W -> String -> Loc -> (String, String)
mkOneLocal (w@(W ctx mid _ _ _ _)) name loc =
  let fid = nextFresh ctx
  let key = "\{mid}\{sep}local\{sep}\{name}\{sep}\{intToString fid}"
  recordLocal w key name loc
  (name, key)

-- ── accessors ────────────────────────────────────────────────────────────────
ctxOf : W -> Ctx
ctxOf (W ctx _ _ _ _ _) = ctx

uriOf : W -> String
uriOf (W _ _ uri _ _ _) = uri

locWithUriOf : W -> Loc -> Loc
locWithUriOf w l = withUri (uriOf w) l

-- a prop param paired with its OWN name-token `Loc` (#913 Inc 2b): renaming a
-- prop param must land on its token, not the prop's DProp decl loc.
ppNameLoc : PropParam -> (String, Loc)
ppNameLoc (PropParam n l _ _) = (n, l)

ifName : IfaceMethod -> String
ifName (IfaceMethod n _ _ _) = n

-- ── def collection (top-level binders, with real #331 name Locs) ─────────────
-- a def entry: (namespace, name, key, defLoc, isPub, whether defLoc is the name's own
-- token rather than its declaration's).
data DefEntry = DefEntry String String String Loc Bool Bool

collectDefs : Ctx ->
  HashMap String Unit ->
  String ->
  String ->
  List (Decl, DeclPos) ->
  List DefEntry
collectDefs ctx expSet mid uri xs0 = go xs0
  where
    go [] = []
    go ((d, p) :: rest) =
      let loc = nameLocOf uri p
      let entries = defsOfDecl ctx expSet mid uri d loc p
      let site = Declared {
        dcKey = "",
        dcNs = nsVal,
        dcName = "",
        dcModule = mid,
        dcOwner = declOwner d,
        dcUri = uri,
        dcLoc = loc,
        dcExact = True,
        dcPublic = False,
        dcForm = FormSignature,
        dcFirst = declPosLine p,
        dcLast = declPosEndLine p,
      }
      declareSignature ctx expSet site d
      each (declareEntry ctx site (isInterface d)) entries
      entries ++ go rest

declareSignature : Ctx -> HashMap String Unit -> Declared -> Decl -> Unit
declareSignature ctx expSet site d = match bareDecl d
  DTypeSig pub n _ _ => declare ctx { site |
    dcKey = mkKey site.dcModule nsVal n,
    dcName = n,
    dcPublic = valuePub ctx expSet pub n,
  }
  _ => ()

-- a declaration without its attributes.
bareDecl : Decl -> Decl
bareDecl (DAttrib _ inner) = bareDecl inner
bareDecl d = d

-- An interface's `nsIface` entry repeats its `nsTy` one, so it is no declaration.
declareEntry : Ctx -> Declared -> Bool -> DefEntry -> Unit
declareEntry ctx site iface (DefEntry ns name key loc pub exact) =
  if ns /= nsIface then
    declare ctx { site |
      dcKey = key,
      dcNs = ns,
      dcName = name,
      dcOwner = if isMember ns then site.dcOwner else None,
      dcLoc = loc,
      dcExact = exact,
      dcPublic = pub,
      dcForm = if iface && ns == nsTy then FormInterface else FormPlain,
    }

declare : Ctx -> Declared -> Unit
declare ctx row =
  bump ctx
  ctx.declared := row :: !ctx.declared

isInterface : Decl -> Bool
isInterface d = match bareDecl d
  DInterface { ... } => True
  _ => False

isMember : String -> Bool
isMember ns = ns == nsCtor || ns == nsField || ns == nsMethod

declOwner : Decl -> Option String
declOwner d = match bareDecl d
  DData { dataName, ... } => Some dataName
  DNewtype { newtypeName, ... } => Some newtypeName
  DInterface { name, methods = _, ... } => Some name
  _ => None

-- A VALUE's export flag lives on its `export foo : T` SIGNATURE, not on the bare
-- `foo = …` definition (idiomatic Medaka), so a def's pub is `declPub OR the name
-- is in the module's sig/def/extern export set` — mirrors resolve's
-- direct value exports (which lists both `DTypeSig True` and `DFunDef True`).
valuePub : Ctx -> HashMap String Unit -> Bool -> String -> Bool
valuePub _ _ True _ = True
valuePub ctx expSet False n = isSome (hmGetC ctx expSet n)

-- names this module exports as VALUES (via sig, def, extern, or let-group).
collectExportedValues : Ctx -> List Decl -> HashMap String Unit
collectExportedValues ctx decls =
  let s = hmNew ()
  collectExpValGo ctx s decls
  s

-- `collectExportedValues`, but `runtime` gives every program its externs, exported
-- or not.
collectPreludeValues : Ctx -> String -> List Decl -> HashMap String Unit
collectPreludeValues ctx mid decls =
  let s = collectExportedValues ctx decls
  if mid == "runtime" then each (noteExtern ctx s) decls
  s

noteExtern : Ctx -> HashMap String Unit -> Decl -> Unit
noteExtern ctx s d = match bareDecl d
  DExtern (ExternDecl { edName, ... }) => hmSetC ctx s edName ()
  _ => ()

collectExpValGo : Ctx -> HashMap String Unit -> List Decl -> Unit
collectExpValGo ctx s xs0 = go xs0
  where
    go [] = ()
    go ((DTypeSig True n _ _) :: rest) =
      hmSetC ctx s n ()
      go rest
    go ((DFunDef True n _ _ _ _) :: rest) =
      hmSetC ctx s n ()
      go rest
    go ((DExtern (ExternDecl { edPub = True, edName = n, ... })) :: rest) =
      hmSetC ctx s n ()
      go rest
    go ((DLetGroup True binds) :: rest) =
      collectLetNames ctx s binds
      go rest
    go ((DAttrib _ inner) :: rest) = go (inner :: rest)
    go (_ :: rest) = go rest

collectLetNames : Ctx -> HashMap String Unit -> List LetBind -> Unit
collectLetNames ctx s xs0 = go xs0
  where
    go [] = ()
    go ((LetBind n _ _ _) :: rest) =
      hmSetC ctx s n ()
      go rest

nameLocOf : String -> DeclPos -> Loc
nameLocOf uri p = match declPosNameLoc p
  Some l => withUri uri l
  None => dummyLoc uri

-- Record every def entry for one decl into `defs`/`occ` and return them (for the
-- module's own env + export tables).  A constructor, a short-form record's field and an
-- interface method sit at their own tokens (`declPosChildLocs`).  Where the parser
-- pins none, the entry carries the declaration's name `Loc` and records no occurrence
-- there, so that name keeps one binder.
defsOfDecl : Ctx ->
  HashMap String Unit ->
  String ->
  String ->
  Decl ->
  Loc ->
  DeclPos ->
  List DefEntry
defsOfDecl ctx expSet mid uri arg40 loc p = go arg40
  where
    go (DFunDef pub n _ _ _ _) = [
      emitDef
        ctx
        uri
        (DefEntry
          nsVal
          n
          (mkKey mid nsVal n)
          loc
          (valuePub ctx expSet pub n)
          True),
    ]
    go (DExtern (ExternDecl { edPub = pub, edName = n, ... })) = [
      emitDef
        ctx
        uri
        (DefEntry
          nsVal
          n
          (mkKey mid nsVal n)
          loc
          (valuePub ctx expSet pub n)
          True),
    ]
    go (DTypeSig _ _ _ _) = []
    go (DLetGroup pub binds) =
      map (letGroupDef ctx expSet mid uri loc pub) binds
    go (DData { dataVis = vis, dataName = n, dataCtors = variants }) =
      let tyDef =
        emitDef
          ctx
          uri
          (DefEntry nsTy n (mkKey mid nsTy n) loc (dataIsPub vis) True)
      scope ctx (TypeCtors (mkKey mid nsTy n) (map variantName variants))
      tyDef
        :: variantDefs
          ctx
          mid
          uri
          loc
          (ctorsPub vis)
          variants
          (childLocsOf uri p)
    go (DNewtype { newtypePub = pub, newtypeName = n, newtypeCtor = con }) =
      let tyDef =
        emitDef ctx uri (DefEntry nsTy n (mkKey mid nsTy n) loc pub True)
      scope ctx (TypeCtors (mkKey mid nsTy n) [con])
      -- the constructor stays in its module (docs/spec/SYNTAX.md § Modules)
      let site = childSite (childLocsOf uri p)
      [tyDef, memberDef ctx mid uri loc False nsCtor con site]
    go (DTypeAlias { tyAliasPub = pub, tyAliasName = n }) =
      [emitDef ctx uri (DefEntry nsTy n (mkKey mid nsTy n) loc pub True)]
    go (DEffect pub n _ _ _ _) = [
      emitDef ctx uri (DefEntry nsEffect n (mkKey mid nsEffect n) loc pub True),
    ]
    go (DInterface { pub, name, methods, ... }) =
      let tyDef =
        emitDef ctx uri (DefEntry nsTy name (mkKey mid nsTy name) loc pub True)
      -- env/export-only: NOT `emitDef`, so no second binder lands on `name`'s span.
      let ifaceDef = DefEntry nsIface name (mkKey mid nsIface name) loc pub True
      scope
        ctx
        (InterfaceMethods
          (mkKey mid nsIface name)
          (map (m => (ifName m, mkKey mid nsMethod (ifName m))) methods))
      tyDef
        :: ifaceDef
        :: methodDefs ctx mid uri loc pub methods (childLocsOf uri p)
    go (DImpl { ... }) = []
    go (DAttrib _ inner) = go inner
    go _ = []

letGroupDef : Ctx ->
  HashMap String Unit ->
  String ->
  String ->
  Loc ->
  Bool ->
  LetBind ->
  DefEntry
letGroupDef ctx expSet mid uri fallback pub b =
  let (n, loc) = letBindSite fallback b
  emitDef
    ctx
    uri
    (DefEntry
      nsVal
      n
      (mkKey mid nsVal n)
      (withUri uri loc)
      (valuePub ctx expSet pub n)
      True)

-- [locs] is the declaration's `declPosChildLocs`: one token per constructor, or, for a
-- short-form record `data X = { … }`, one per field.
variantDefs : Ctx ->
  String ->
  String ->
  Loc ->
  Bool ->
  List Variant ->
  List (Option Loc) ->
  List DefEntry
variantDefs ctx mid uri loc pub variants locs0 = go variants locs0
  where
    def ns name site = memberDef ctx mid uri loc pub ns name site
    go [] _ = []
    go ((Variant cn (ConNamed fields True)) :: rest) locs =
      let n = length fields
      scope ctx (RecordCtor (mkKey mid nsCtor cn))
      def nsCtor cn None
        :: zipFields fields (take n locs) ++ go rest (drop n locs)
    go ((Variant cn (ConNamed fields False)) :: rest) locs =
      scope ctx (RecordCtor (mkKey mid nsCtor cn))
      def nsCtor cn (childSite locs)
        :: zipFields fields [] ++ go rest (drop 1 locs)
    go ((Variant cn (ConPos _)) :: rest) locs =
      def nsCtor cn (childSite locs) :: go rest (drop 1 locs)
    zipFields [] _ = []
    zipFields ((Field f _) :: fs) [] = def nsField f None :: zipFields fs []
    zipFields ((Field f _) :: fs) (l :: ls) = def nsField f l :: zipFields fs ls

childSite : List (Option Loc) -> Option Loc
childSite (l :: _) = l
childSite [] = None

-- the entry of a constructor, field or method at its own token [site], or at its
-- declaration's name [loc] when the parser pinned none.
memberDef : Ctx ->
  String ->
  String ->
  Loc ->
  Bool ->
  String ->
  String ->
  Option Loc ->
  DefEntry
memberDef ctx mid uri loc pub ns name site =
  emitDef
    ctx
    uri
    (DefEntry
      ns
      name
      (mkKey mid ns name)
      (childLocOr loc site)
      pub
      (isSome site))

-- An interface method's DECLARATION def site is its OWN name token (#1013).
--
-- It must not be the decl's `loc` — the INTERFACE's name-token span — which
-- records weigh's def at `Weighed` for `interface Weighed a where weigh : …`.
-- Against references that is a misleading highlight; against `rename` it is
-- source corruption, because renaming weigh would overwrite the
-- interface's own type name (`interface newName a`) — the #964 / #1002 class.
--
-- Zipped with `declPosChildLocs` POSITIONALLY, which is exact here: the parser
-- emits one `IfaceMethod` per CLAUSE LINE of the `where` body (a default body is
-- its own entry with the same name — `interface Greet a where greet : … / greet _
-- = 0 / shout : …` parses to `[greet, greet, shout]`), and `methodNameIdxs`
-- emits one index per the same clause lines.  Measured on the binary, `Ord` in
-- `stdlib/core.mdk` gives `methods(13)` against `childLocs(13)`, aligned.  So a
-- defaulted method correctly ends up with TWO def sites under one key — its
-- signature head and its default head — exactly as a multi-clause `DFunDef` does
-- (#964), and a rename must edit both.
--
-- Defensive on a short/absent child list — fall back to the decl's own `Loc`
-- rather than dropping the entry, so a parser gap costs precision, never the
-- binder (the posture `implHeadsGo`/`zipFieldIdxs` already take).
methodDefs : Ctx ->
  String ->
  String ->
  Loc ->
  Bool ->
  List IfaceMethod ->
  List (Option Loc) ->
  List DefEntry
-- Bound: a where-local go would take seven parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
methodDefs _ _ _ _ _ [] _ = []
methodDefs ctx mid uri loc pub (m :: ms) [] =
  memberDef ctx mid uri loc pub nsMethod (ifName m) None
    :: methodDefs ctx mid uri loc pub ms []
methodDefs ctx mid uri loc pub (m :: ms) (c :: cs) =
  memberDef ctx mid uri loc pub nsMethod (ifName m) c
    :: methodDefs ctx mid uri loc pub ms cs

emitDef : Ctx -> String -> DefEntry -> DefEntry
emitDef ctx uri (d@(DefEntry _ _ key loc _ exact)) =
  if exact then recordDef ctx key uri loc else pushDef ctx key uri loc
  d

dataIsPub : DataVis -> Bool
dataIsPub VisPrivate = False
dataIsPub _ = True

ctorsPub : DataVis -> Bool
ctorsPub VisPublic = True
ctorsPub _ = False

-- ── body walk over decls (uses the assembled useEnv) ─────────────────────────
-- `recordImplHeads` runs HERE, not in `defsOfDecl`, for two reasons: it needs the
-- assembled `useEnv` (only available in this phase — `collectDefs` runs before
-- `processImports`) to reach the interface's origin key, and it needs the decl's
-- CHILD name `Loc`s, which `walkDeclBody` is not handed.  See `recordImplHeads`.
walkDecls : W -> List (Decl, DeclPos) -> Unit
walkDecls _ [] = ()
walkDecls w ((d, p) :: rest) =
  let loc = nameLocOf (uriOf w) p
  openSpan w p
  recordImplHeads w d loc p
  recordSigName w d loc
  recordAlias w d
  walkDeclBody w d loc
  walkDecls w rest

openSpan : W -> DeclPos -> Unit
openSpan w p =
  let ctx = ctxOf w
  let lines = (declPosLine p, declPosEndLine p)
  ctx.span := lines
  pushRow ctx ctx.spans (uriOf w) lines

recordAlias : W -> Decl -> Unit
recordAlias w d = match bareDecl d
  DTypeAlias { tyAliasName, tyAliasRhs, ... } => match headTypeKey w tyAliasRhs
    Some key =>
      let (W ctx mid _ _ _ _) = w
      hmSetC ctx ctx.aliases (mkKey mid nsTy tyAliasName) key
    None => ()
  _ => ()

-- `walkDecls` over a library module: what it declares and which instances it gives,
-- not what its bodies use.
walkSurface : W -> List (Decl, DeclPos) -> Unit
walkSurface _ [] = ()
walkSurface w ((d, p) :: rest) =
  let loc = nameLocOf (uriOf w) p
  openSpan w p
  recordImplHeads w d loc p
  recordSigName w d loc
  recordAlias w d
  recordInstances w loc d
  walkSurface w rest

-- A value signature's name token is a def site of the binding it types, under
-- the SAME key as the binding's clause heads (#1025): rename must rewrite it,
-- or the orphaned signature silently stops constraining the renamed binding.
recordSigName : W -> Decl -> Loc -> Unit
recordSigName w decl0 loc = go decl0
  where
    go (DTypeSig _ n _ _) =
      let (W ctx mid uri _ _ _) = w
      recordDef ctx (mkKey mid nsVal n) uri loc
    go (DAttrib _ inner) = go inner
    go _ = ()

-- A decl's CHILD name-token `Loc`s (one per interface/impl method clause head,
-- per data variant, …), re-based onto this module's uri.  `None` where the
-- parser could not pin a token (`declChildSpansOf` is defensively partial).
-- Called ONLY from the `DImpl` arm below and `defsOfDecl`'s `DInterface` arm
-- (#1013): Medaka is strict, so computing it for every decl and discarding it for
-- all but those two would allocate a fresh list per `data`/`newtype` in the
-- project for nothing.
childLocsOf : String -> DeclPos -> List (Option Loc)
childLocsOf uri p = map (mapChildLoc uri) (declPosChildLocs p)

mapChildLoc : String -> Option Loc -> Option Loc
mapChildLoc _ None = None
mapChildLoc uri (Some l) = Some (withUri uri l)

-- ── impl-method clause heads (#1002) ────────────────────────────────────────
-- An `impl`'s method heads are recorded as NEITHER a def nor a use by default — the
-- def pass returns `[]` for `DImpl` and the body walk discards the method NAME —
-- so `impl Sized Box where sizeOf Small = 1 / sizeOf Big = 100` would put nothing at
-- all in the index.  references on sizeOf would then return the interface
-- declaration and the call sites but NOT the impls, and a rename off that set
-- would rename the interface method while leaving every `impl` defining the OLD
-- name — the #964 failure mode, one namespace over.
--
-- KEYING (the decision that makes rename correct): a head lands on the SAME
-- BinderKey as the interface's method declaration, NOT an impl-qualified key.
-- An impl method is not an independent binder; it is a definition OF that
-- method, and renaming the method must edit every one of them or the program
-- silently changes meaning.  It is also what references should return — the
-- LSP convention is that find-references on an interface method includes its
-- implementations.  Distinguishing WHICH impl a head belongs to stays expressible
-- from the head's own `Loc`, which is inside exactly one `impl`.
--
-- WHICH interface's key is decided by the impl header's OWN interface name via
-- `ifaceModId` — see there for why the bare method name is not a usable handle
-- (two interfaces declaring `tag` share one `useEnv` slot, and an impl need not
-- import the method name at all).
--
-- Accumulating (post-#964): K impls × N clauses each all coexist under the one
-- key at K×N distinct `Loc`s, and `pushDef`'s dedup only ever collapses two
-- records of the SAME (uri, span) — which distinct clause heads never are.
--
-- Runs for the DImpl arm only; every other decl is a no-op.  `DAttrib` is peeled
-- because `declChildNameIdxs` itself derives child spans from the INNER decl.
-- The interface's module id is resolved ONCE per impl decl, not per method.
recordImplHeads : W -> Decl -> Loc -> DeclPos -> Unit
recordImplHeads w x0 loc p = go x0
  where
    go (DAttrib _ inner) = go inner
    go (DImpl { iface, implSource, tys, methods, ... }) =
      let locs = childLocsOf (uriOf w) p
      implHeadsGo w (ifaceModId w iface) loc methods locs
      pushInstance
        w
        False
        iface
        (childLocOr loc (map (locWithUriOf w) (implIfaceLoc implSource)))
        (filterMap (headTypeKey w) tys)
        (methodHeads methods locs)
    go _ = ()

    methodHeads [] _ = []
    methodHeads ((ImplMethod n _ _) :: ms) [] = (n, loc) :: methodHeads ms []
    methodHeads ((ImplMethod n _ _) :: ms) (l :: ls) =
      (n, childLocOr loc l) :: methodHeads ms ls

pushInstance : W ->
  Bool ->
  String ->
  Loc ->
  List String ->
  List (String, Loc) ->
  Unit
pushInstance w derived iface loc types methods =
  let ctx = ctxOf w
  let (first, last) = !ctx.span
  bump ctx
  ctx.impls :=
    ImplSite {
        isIface = ifaceTyKey (resolveIface w iface),
        isTypes = types,
        isUri = uriOf w,
        isLoc = loc,
        isMethods = methods,
        isDerived = derived,
        isFirst = first,
        isLast = last,
      }
      :: !ctx.impls

-- the key of the type constructor at the head of [ty], when it has one.
headTypeKey : W -> Ty -> Option String
headTypeKey w (TyCon { tyConName = name }) = Some (resolveIn w nsTy name)
headTypeKey w (TyApp f _) = headTypeKey w f
headTypeKey w (TyQual t _ _) = headTypeKey w t
headTypeKey _ _ = None

-- The interface uses in a declaration's head: `impl I T`, and each `deriving` entry
-- with the instance it stands for.
recordInstances : W -> Loc -> Decl -> Unit
recordInstances w loc decl = match bareDecl decl
  DImpl { iface, implSource, tys, ... } =>
    recordImplIfaceUse w iface (implIfaceLoc implSource)
    walkTys w loc tys
  DData { dataName, dataDerives, ... } =>
    each (recordDerive w dataName) dataDerives
  DNewtype { newtypeName, newtypeDerives, ... } =>
    each (recordDerive w newtypeName) newtypeDerives
  _ => ()

recordDerive : W -> String -> DeriveRef -> Unit
recordDerive w _ (DeriveRef iface None) = recordIfaceMention w iface
recordDerive w tyName (DeriveRef iface (Some l)) =
  let loc = endToken (lastSegment iface) (locWithUriOf w l)
  recordRef (ctxOf w) (ifaceTyKey (resolveIface w iface)) (uriOf w) loc
  pushInstance w True iface loc [resolveIn w nsTy tyName] []

-- Zip methods with child `Loc`s POSITIONALLY: `methodNameIdxs` (parser.mdk)
-- emits one index per clause line of the `where` body, and `ImplMethod` is one
-- CLAUSE (`ImplMethod String (List Pat) Expr` — no clause list), so the two run
-- 1:1.  Defensive on a short/absent child list — fall back to the decl's own
-- `Loc` rather than dropping the head, so a parser gap costs precision, never
-- the whole entry (the same posture `zipFieldIdxs` takes).
implHeadsGo : W -> String -> Loc -> List ImplMethod -> List (Option Loc) -> Unit
implHeadsGo w ifaceMid loc xs0 xs1 = go xs0 xs1
  where
    go [] _ = ()
    go ((ImplMethod n _ _) :: rest) [] =
      recordImplHead w ifaceMid n loc
      go rest []
    go ((ImplMethod n _ _) :: rest) (c :: cs) =
      recordImplHead w ifaceMid n (childLocOr loc c)
      go rest cs

-- The `Sized` token of `impl Sized Box` is a USE of the interface (#1014).  The
-- interface's one recorded binder lives in `nsTy` (see `nsIface`: no def is ever
-- recorded under `nsIface`), so the use is filed under the `nsTy` twin of the key
-- `resolveIface` found, which is the key references on the declaration reads.
-- `None` for a compiler-generated impl (`deriving`), which has no token.
recordImplIfaceUse : W -> String -> Option Loc -> Unit
recordImplIfaceUse _ _ None = ()
recordImplIfaceUse w iface (Some l) =
  recordRef
    (ctxOf w)
    (ifaceTyKey (resolveIface w iface))
    (uriOf w)
    (endToken (lastSegment iface) (locWithUriOf w l))

-- `<mid>\tiface\t<name>` -> `<mid>\tty\t<name>`.
ifaceTyKey : String -> String
ifaceTyKey k = match splitOnChar '\t' k
  mid :: _ :: name :: _ => mkKey mid nsTy name
  _ => k

childLocOr : Loc -> Option Loc -> Loc
childLocOr fb None = fb
childLocOr _ (Some l) = l

recordImplHead : W -> String -> String -> Loc -> Unit
recordImplHead w ifaceMid n loc =
  recordDef (ctxOf w) (mkKey ifaceMid nsMethod n) (uriOf w) loc

walkDeclBody : W -> Decl -> Loc -> Unit
walkDeclBody w x0 loc = go x0
  where
    go (DFunDef _ _ pats body _ _) =
      each (walkPat w loc) pats
      let frame = mkNamedFrame w (flatMap (patBinders loc) pats)
      walkExpr w [frame] loc body
    go (DTypeSig _ _ ty _) = walkTy w loc ty
    go (DExtern (ExternDecl { edTy = ty, edBinds, ... })) =
      walkTy w loc ty
      each (b => each (recordInert w) ["bind", b.ebHost]) edBinds
    go (d@(DData { dataParams, dataParamKinds, dataCtors = variants, dataCtorBinders, ... })) =
      walkTyParams w dataParams dataParamKinds
      each (walkCtorBinders w) dataCtorBinders
      walkVariants w loc variants
      recordInstances w loc d
    go (d@(DNewtype { newtypeParams, newtypeParamKinds, newtypeCtorBinders, newtypeFieldTy = fieldTy, ... })) =
      walkTyParams w newtypeParams newtypeParamKinds
      walkCtorBinders w newtypeCtorBinders
      walkTy w loc fieldTy
      recordInstances w loc d
    go (DTypeAlias { tyAliasParams, tyAliasParamKinds, tyAliasRhs = rhs, ... }) =
      walkTyParams w tyAliasParams tyAliasParamKinds
      walkTy w loc rhs
    go (DEffect _ _ domain axes _ _) =
      each (recordInert w) (toList domain)
      each
        ((axis, kind) =>
          recordInert w axis
          recordInert w kind)
        axes
    go (DUse _ path useLoc) = walkImport w (withUri (uriOf w) useLoc) path
    go (DInterface { typarams, typaramKinds, supers, methods, ... }) =
      walkTyParams w typarams typaramKinds
      each
        (s =>
          recordIfaceMention w s.superHead
          each (recordInert w) s.superParams)
        supers
      walkIfaceMethods w loc methods
    go (d@(DImpl { reqs, methods, ... })) =
      recordInstances w loc d
      each (walkRequire w loc) reqs
      walkImplMethods w loc methods
    go (DProp _ _ params _ body) =
      each ((PropParam _ _ _ ty) => walkTy w loc ty) params
      let frame = mkNamedFrame w (map ppNameLoc params)
      walkExpr w [frame] loc body
    go (DTest _ _ _ body) = walkExpr w [] loc body
    go (DLetGroup _ binds) = walkBinds w [] loc binds
    go (DAttrib attrs inner) =
      each (attributeName >> recordInert w) attrs
      go inner

attributeName : Attr -> String
attributeName (AttrDeprecated _) = "deprecated"
attributeName AttrInline = "inline"
attributeName AttrMustUse = "must_use"
attributeName AttrNoInline = "noinline"

walkCtorBinders : W -> List (String, KindAnn) -> Unit
walkCtorBinders w binders =
  walkTyParams w (map fst binders) (map (b => Some (snd b)) binders)

walkRequire : W -> Loc -> Require -> Unit
walkRequire w loc r =
  recordIfaceMention w r.requireHead
  walkTys w loc r.requireArgs

walkVariants : W -> Loc -> List Variant -> Unit
walkVariants w loc xs0 = go xs0
  where
    go [] = ()
    go ((Variant _ payload) :: rest) =
      walkPayload w loc payload
      go rest

walkPayload : W -> Loc -> ConPayload -> Unit
walkPayload w loc (ConPos tys) = walkTys w loc tys
walkPayload w loc (ConNamed fields _) = walkFieldTys w loc fields

walkFieldTys : W -> Loc -> List Field -> Unit
walkFieldTys w loc xs0 = go xs0
  where
    go [] = ()
    go ((Field _ ty) :: rest) =
      walkTy w loc ty
      go rest

walkIfaceMethods : W -> Loc -> List IfaceMethod -> Unit
walkIfaceMethods w loc xs0 = go xs0
  where
    go [] = ()
    go ((IfaceMethod _ ty mdef _) :: rest) =
      walkTy w loc ty
      walkMethodDefault w loc mdef
      go rest

walkMethodDefault : W -> Loc -> Option MethodDefault -> Unit
walkMethodDefault _ _ None = ()
walkMethodDefault w loc (Some (MethodDefault clauses)) =
  walkClauses w [] loc clauses

walkImplMethods : W -> Loc -> List ImplMethod -> Unit
walkImplMethods w loc xs0 = go xs0
  where
    go [] = ()
    go ((ImplMethod _ pats body) :: rest) =
      each (walkPat w loc) pats
      let frame = mkNamedFrame w (flatMap (patBinders loc) pats)
      walkExpr w [frame] loc body
      go rest

-- ── env + export assembly (per module, in dependency order) ──────────────────
-- Imports go into this module's useEnv first and its own defs (pub or not) over them,
-- since a module's own declaration is the nearer rung; PUBLIC defs also become
-- export origins.  Imports resolve local names to the ORIGIN key of an already-
-- processed dependency; `pub import` re-exports thread the true origin forward.
addOwnToEnv : Ctx ->
  HashMap String String ->
  HashMap String (List String) ->
  List DefEntry ->
  Unit
addOwnToEnv ctx useEnv clash xs0 = go xs0
  where
    go [] = ()
    go ((DefEntry ns name key _ _ _) :: rest) =
      let slot = scopeSlot ns name
      hmSetC ctx useEnv slot key
      hmSetC ctx clash slot []
      go rest

registerExports : Ctx -> String -> List DefEntry -> List Decl -> Unit
registerExports ctx mid ownDefs decls =
  registerOwnExports ctx mid ownDefs
  registerReExports ctx mid ownDefs decls

registerOwnExports : Ctx -> String -> List DefEntry -> Unit
registerOwnExports ctx mid xs0 = go xs0
  where
    go [] = ()
    go ((DefEntry ns name key _ pub _) :: rest) =
      whenPub ctx mid ns name key pub
      go rest

whenPub : Ctx -> String -> String -> String -> String -> Bool -> Unit
whenPub ctx mid ns name key True = addExport ctx mid ns name key
whenPub ctx mid ns name key False =
  if isSubjectIn ctx.sibs mid then addPrivate ctx mid ns name key

-- record a non-exported name of a test subject, visible to its sibling only:
-- the subject's own private defs and every name the subject imports.
addPrivate : Ctx -> String -> String -> String -> String -> Unit
addPrivate ctx mid ns name originKey = addEntry ctx True mid ns name originKey

-- the origin key of `o` in `srcMod` as seen by importer `me`: its exports, and
-- for the subject's own test sibling also its private names.
originFor : Ctx -> String -> String -> String -> String -> Option String
originFor ctx me srcMod ns o =
  let slot = mkKey srcMod ns o
  match originIn ctx False slot
    Some k => Some k
    None => match viewFor ctx.sibs me srcMod
      FullView => originIn ctx True slot
      ExportedView => None

-- record `<mid> exports <name>@<ns>` with origin key, both in the flat originOf
-- map (O(1) member lookup) and the per-module list (wildcard enumeration).
addExport : Ctx -> String -> String -> String -> String -> Unit
addExport ctx mid ns name originKey =
  addEntry ctx False mid ns name originKey
  if ns == nsEffect then scope ctx (EffectLabel mid name originKey)

addTypeOrigin : Ctx -> String -> String -> Unit
addTypeOrigin ctx slot originKey =
  let known = optionOr [] (hmGetC ctx ctx.tyOrigins slot)
  -- Bound: the types of one name one module exports.
  -- lint-disable-next-line rule-list-as-set
  if not (any (== originKey) known) then scope ctx (TypeOrigin slot originKey)

addEntry : Ctx -> Bool -> String -> String -> String -> String -> Unit
addEntry ctx hidden mid ns name originKey =
  let slot = mkKey mid ns name
  let flat = originTable ctx hidden
  -- a module's own declaration is what its name exports, over one it re-exports
  if hmGetC ctx flat slot /= Some slot then
    scope ctx (Origin hidden slot originKey)
  if ns == nsTy then addTypeOrigin ctx slot originKey
  scope ctx (Member hidden mid ns name originKey)

-- The rows [mid]'s `export import`s carry, but for a name the module exports a
-- declaration of its own under.
registerReExports : Ctx -> String -> List DefEntry -> List Decl -> Unit
registerReExports ctx mid ownDefs decls = match reExportPaths decls
  [] => ()
  paths =>
    let rowsOf = reExportRows ctx mid
    let slotOf = carriedSlot ctx
    let ownSlot (DefEntry ns name key _ pub _) =
      if pub then Some (slotOf (ns, name, key)) else None
    let own = omFromNames (filterMap ownSlot ownDefs) omEmpty
    addExports
      ctx
      mid
      (filter
        (row => not (omHasKey (slotOf row) own))
        (carriedRows slotOf (map slotOf << rowsOf) rowsOf paths))

addExports : Ctx -> String -> List (String, String, String) -> Unit
addExports ctx mid rows =
  each ((ns, name, key) => addExport ctx mid ns name key) rows

reExportPaths : List Decl -> List UsePath
reExportPaths decls =
  filterMap
    (d => match bareDecl d
      DUse True path _ => Some path
      _ => None)
    decls

-- The name a carried row settles: a value and a method share one namespace, and a
-- type and an interface, both filed under `nsTy`, do not.
carriedSlot : Ctx -> (String, String, String) -> String
carriedSlot ctx (ns, name, key) =
  let ifaceKey = mkKey (keyModId key) nsIface name
  let space =
    if ns == nsMethod then
      nsVal
    else if ns == nsTy && isSome (originIn ctx False ifaceKey) then
      nsIface
    else
      ns
  scopeSlot space name

-- The rows `(namespace, name, origin key)` an `export import` of [path] carries, in
-- every namespace its source exports the name under.  Only a `T(..)` member carries a
-- constructor.
reExportRows : Ctx -> String -> UsePath -> List (String, String, String)
reExportRows ctx _ (UseName ns) = match splitLastL ns
  Some (pre, nm) => exportedRows ctx (joinDotL pre) nm plainNamespaces
  None => []
reExportRows ctx mid (UseGroup srcPath members) =
  flatMap (memberReExports ctx mid (joinDotL srcPath)) members
reExportRows ctx _ (UseWild srcPath) =
  let srcMod = joinDotL srcPath
  surfaceRows ctx srcMod (membersIn ctx False srcMod) []
reExportRows _ _ (UseAlias _ _) = []

memberReExports : Ctx ->
  String ->
  String ->
  UseMember ->
  List (String, String, String)
memberReExports ctx mid srcMod (UseMember o True _ _) =
  exportedRows ctx srcMod o namespaces ++ typeCtorRows ctx mid srcMod o
memberReExports ctx _ srcMod (UseMember o False _ _) =
  exportedRows ctx srcMod o plainNamespaces

exportedRows : Ctx ->
  String ->
  String ->
  List String ->
  List (String, String, String)
exportedRows ctx srcMod o = filterMap (ns =>
  map (key => (ns, o, key)) (originIn ctx False (mkKey srcMod ns o)))

namespaces : List String
namespaces = nsCtor :: plainNamespaces

-- The namespaces a plain member or a dotted name binds: it brings no constructor
-- (docs/spec/SYNTAX.md's import table).
plainNamespaces : List String
plainNamespaces = [nsVal, nsTy, nsIface, nsMethod, nsEffect]

-- What a wildcard import of [mid] binds, from the rows it exports and, for its test
-- sibling, the rows [hidden] it keeps to itself: its own declaration of a name settles
-- the name in its namespace (docs/spec/SHADOW-SEMANTICS.md L10(a)).  Two methods both
-- stay, unless the other came by an import the module does not re-export.
surfaceRows : Ctx ->
  String ->
  List (String, String, String) ->
  List (String, String, String) ->
  List (String, String, String)
surfaceRows ctx mid exported hidden =
  let keys = hmNew ()
  each ((_, _, key) => hmSetC ctx keys key ()) exported
  each ((_, _, key) => hmSetC ctx keys key ()) hidden
  let holds m ns name = isSome (hmGetC ctx keys (mkKey m ns name))
  -- An interface's name is filed under `nsTy` too, and there an interface and a type
  -- do not hide each other.
  let kept hidesMethod (ns, name, key) =
    let own space = holds mid space name
    key == mkKey mid ns name
      || not (if ns == nsMethod then
        own nsVal || hidesMethod && own nsMethod
      else if ns == nsVal then
        own nsVal || own nsMethod
      else if ns == nsTy then
        own nsTy && own nsIface == holds (keyModId key) nsIface name
      else
        own ns)
  filter (kept False) exported ++ filter (kept True) hidden

-- ── imports → this module's useEnv (all DUse, pub or not) ────────────────────
-- Where one module's imports land.
--   impEnv   : the module's useEnv
--   impAlias : the modules each of its qualifiers names
--   impClash : the further keys two imports of one rung bind a slot to
--   impTrack : the module is a test subject, so every name it imports is also
--              recorded private to it (`addPrivate`), which is how its sibling
--              sees "the names the subject itself imports"
data ImportScope = ImportScope {
  impCtx : Ctx,
  impMe : String,
  impEnv : HashMap String String,
  impAlias : HashMap String (List String),
  impClash : HashMap String (List String),
  impTrack : Bool,
}

-- One import's rows `(namespace, local, origin key)`, bound in source order under
-- `explicitOverWild`: a wildcard's row for a name an explicit import binds in that
-- namespace is left out, so the explicit binding is the one `impEnv` keeps.
processImports : ImportScope -> List Decl -> List Decl -> Unit
processImports sc decls examples =
  bindImportRows
    sc
    (explicitOverWild importRowKey (_ => True) (importRows sc) decls)
  bindImportRows sc (unboundRows sc (flatMap (importLabelRows sc) decls))
  importAliases sc decls
  importAliases sc (qualifierAliases (decls ++ examples) decls)

bindImportRows : ImportScope -> List (String, String, String) -> Unit
bindImportRows sc rows =
  forEachUnit rows ((ns, l, originKey) => bindImported sc ns l originKey)

-- Any import of a module brings every effect label it exports, bare
-- (docs/spec/SYNTAX.md's import table), behind a label an import names.
importLabelRows : ImportScope -> Decl -> List (String, String, String)
importLabelRows sc d = match importPathOf d
  Some path if useModId path /= "core" =>
    map
      ((name, key) => (nsEffect, name, key))
      (labelsIn sc.impCtx (useModId path))
  _ => []

unboundRows : ImportScope ->
  List (String, String, String) ->
  List (String, String, String)
unboundRows sc rows =
  filter (row => isNone (hmGetC sc.impCtx sc.impEnv (importRowKey row))) rows

importRowKey : (String, String, String) -> String
importRowKey (ns, l, _) = scopeSlot ns l

importAliases : ImportScope -> List Decl -> Unit
importAliases _ [] = ()
importAliases sc ((DUse _ (UseAlias srcPath alias) _) :: rest) =
  hmSetC
    sc.impCtx
    sc.impAlias
    alias
    (joinDotL srcPath :: optionOr [] (hmGetC sc.impCtx sc.impAlias alias))
  importAliases sc rest
importAliases sc ((DAttrib _ inner) :: rest) = importAliases sc (inner :: rest)
importAliases sc (_ :: rest) = importAliases sc rest

importRows : ImportScope -> Decl -> List (String, String, String)
importRows sc d = match importPathOf d
  Some path => importPathRows sc path
  None => []

importPathRows : ImportScope -> UsePath -> List (String, String, String)
importPathRows sc (UseName ns) = match splitLastL ns
  Some (pre, nm) => importPlainRows sc (joinDotL pre) nm nm
  None => []
importPathRows sc (UseGroup srcPath members) =
  flatMap (importMemberRows sc (joinDotL srcPath)) members
importPathRows sc (UseWild srcPath) = importWildRows sc (joinDotL srcPath)
importPathRows _ (UseAlias _ _) = []

-- `import m.{T(..)}`: the constructors of `T` that `srcMod` exports enter scope
-- under their own names, after the member itself; a plain member binds none
-- (`importPlainRows`).
importMemberRows : ImportScope ->
  String ->
  UseMember ->
  List (String, String, String)
importMemberRows sc srcMod m =
  let o = useMemberOrigin m
  let (own, ctors) = match m
    UseMember _ True _ _ => (
      importOneRows sc srcMod o (useMemberLocal m),
      typeCtorRows sc.impCtx sc.impMe srcMod o,
    )
    _ => (importPlainRows sc srcMod o (useMemberLocal m), [])
  own ++ ctors

-- The constructors `o(..)` brings from [srcMod] as importer [me] reads it: those of the
-- type the name denotes there, a constructor of another declaration under one of their
-- spellings left out.
typeCtorRows : Ctx ->
  String ->
  String ->
  String ->
  List (String, String, String)
typeCtorRows ctx me srcMod o
  | isNone (originFor ctx me srcMod nsTy o) = []
  | otherwise =
    let slot = mkKey srcMod nsTy o
    let types = typesIn ctx slot
    let named = if any (== slot) types then [slot] else types
    let homes = map keyModId named
    let rowOf c = do
      key <- originFor ctx me srcMod nsCtor c
      if elem (keyModId key) homes then Some (nsCtor, c, key) else None
    filterMap rowOf (flatMap (ctorsIn ctx) named)

forEachUnit : List a -> (a -> Unit) -> Unit
forEachUnit [] _ = ()
forEachUnit (x :: xs) f =
  f x
  forEachUnit xs f

importOneRows : ImportScope ->
  String ->
  String ->
  String ->
  List (String, String, String)
importOneRows sc srcMod o l = flatMap (importNsRows sc srcMod o l) namespaces

-- The rows of a plain member or a dotted name: `importOneRows` without a
-- constructor row, since such an import binds no constructor
-- (docs/spec/SYNTAX.md's import table).
importPlainRows : ImportScope ->
  String ->
  String ->
  String ->
  List (String, String, String)
importPlainRows sc srcMod o l =
  flatMap (importNsRows sc srcMod o l) plainNamespaces

importNsRows : ImportScope ->
  String ->
  String ->
  String ->
  String ->
  List (String, String, String)
importNsRows sc srcMod o l ns = match originFor sc.impCtx sc.impMe srcMod ns o
  Some originKey => [(ns, l, originKey)]
  None => []

-- bring `<ns> <l>` into scope as `originKey`.  Every import this module binds comes
-- through here before its own names do, so a slot already taken by another key is two
-- imports of one rung.
bindImported : ImportScope -> String -> String -> String -> Unit
bindImported sc ns l originKey =
  let slot = scopeSlot ns l
  match hmGetC sc.impCtx sc.impEnv slot
    Some prior if prior /= originKey =>
      hmSetC
        sc.impCtx
        sc.impClash
        slot
        (prior :: optionOr [] (hmGetC sc.impCtx sc.impClash slot))
    _ => ()
  hmSetC sc.impCtx sc.impEnv slot originKey
  if sc.impTrack then
    addPrivate sc.impCtx sc.impMe ns l originKey
    if ns == nsIface then trackMethods sc originKey

-- A subject's sibling reads the methods of an interface the subject imports, though the
-- import binds none of them.
trackMethods : ImportScope -> String -> Unit
trackMethods sc ifaceKey =
  each
    ((name, key) => addPrivate sc.impCtx sc.impMe nsMethod name key)
    (methodsIn sc.impCtx ifaceKey)

importWildRows : ImportScope -> String -> List (String, String, String)
importWildRows sc srcMod =
  let exported = membersIn sc.impCtx False srcMod
  let private = match viewFor sc.impCtx.sibs sc.impMe srcMod
    FullView => membersIn sc.impCtx True srcMod
    ExportedView => []
  surfaceRows sc.impCtx srcMod exported private

-- The names an import is written with.  A member names a declaration, so its token
-- answers a position, and it is kept apart from the uses; the alias `g` of `f as g` is
-- answered by `f`'s declaration too.
walkImport : W -> Loc -> UsePath -> Unit
walkImport _ _ (UseName [] | UseName [_]) = ()
walkImport w loc (UseName ns) = match splitLastL ns
  Some (pre, nm) => recordImported w (joinDotL pre) nm (endToken nm loc)
  None => ()
walkImport w _ (UseGroup srcPath members) =
  each (recordImportMember w (joinDotL srcPath)) members
walkImport _ _ (UseWild _) = ()
walkImport w _ (UseAlias _ alias) = recordInert w alias

recordImportMember : W -> String -> UseMember -> Unit
recordImportMember (w@(W ctx _ uri _ _ _)) srcMod m =
  let name = useMemberOrigin m
  let alias = useMemberLocal m
  let written = withUri uri (useMemberLoc m)
  recordImported w srcMod name (headToken name written)
  match memberKey w srcMod name
    Some key if alias /= name =>
      pushOcc ctx uri (endToken alias written) key
      hmSetC
        ctx
        ctx.renames
        key
        (alias :: optionOr [] (hmGetC ctx ctx.renames key))
    _ => ()

-- One imported name, at its token.
recordImported : W -> String -> String -> Loc -> Unit
recordImported w srcMod name site =
  let ctx = ctxOf w
  let key = match memberKey w srcMod name
    None => extKey nsVal name
    Some known => known
  pushOcc ctx (uriOf w) site key
  pushRow ctx ctx.imports key (uriOf w, site)

memberKey : W -> String -> String -> Option String
memberKey (W ctx me _ _ _ _) srcMod name =
  findMap (ns => originFor ctx me srcMod ns name) importMemberNamespaces

-- `nsIface` is left out: an interface is also in `nsTy`, the key its uses carry.
importMemberNamespaces : List String
importMemberNamespaces = [nsTy, nsVal, nsMethod, nsCtor, nsEffect]

-- Last parse per prelude slot, keyed by the FULL source string (never a path), so
-- an edited prelude re-parses.  The cached value is a function of `src` alone
-- (decls and positions); nothing downstream of seeding reads the parser's loc
-- state without a fresh parse priming it.
preludeParseRuntime : Ref (Option (String, Option (List Decl, Positions)))
preludeParseRuntime = Ref None

preludeParseCore : Ref (Option (String, Option (List Decl, Positions)))
preludeParseCore = Ref None

preludeParseMemo : String -> String -> Option (List Decl, Positions)
preludeParseMemo mid src =
  let slot = if mid == "runtime" then preludeParseRuntime else preludeParseCore
  match !slot
    Some (k, r) if k == src => r
    _ =>
      let r = parseWithPositionsOpt src
      slot := Some (src, r)
      r

-- ── prelude seeding (core + runtime): export origins WITHOUT def recording ───
-- F1: intra-project scope.  Prelude names resolve to stable `core`/`runtime`
-- origin keys so uses group, but the PRELUDE's own decls record no def site, and
-- we never walk prelude bodies.  A project-local `impl Eq MyType` DOES record its
-- method clause heads under `core\tmethod\teq` (#1002) — that is a project-local
-- location joining a prelude key, not a descent into stdlib, and it is what makes
-- references on a prelude method show the impls the user actually wrote.
seedPrelude : Ctx -> String -> String -> Unit
seedPrelude ctx mid src = match preludeParseMemo mid src
  None => ()
  Some (decls, _) =>
    let expSet = collectPreludeValues ctx mid decls
    addExports ctx mid (preludeDefEntries expSet mid decls)
    fillPrelude ctx

-- prelude def entries WITHOUT recording (no defs/occ), keyed like real exports.
-- `expSet` supplies sig-exported value names (same `export foo : T` idiom).
preludeDefEntries : HashMap String Unit ->
  String ->
  List Decl ->
  List (String, String, String)
preludeDefEntries expSet mid xs0 = go xs0
  where
    go [] = []
    go (d :: rest) = preludeDefsOfDecl expSet mid d ++ go rest

preludeDefsOfDecl : HashMap String Unit ->
  String ->
  Decl ->
  List (String, String, String)
preludeDefsOfDecl expSet mid x0 = go x0
  where
    go (DFunDef pub n _ _ _ _) = valEntry expSet mid pub n
    go (DExtern (ExternDecl { edPub = pub, edName = n, ... })) =
      valEntry expSet mid pub n
    go (DData { dataVis = vis, dataName = n, dataCtors = variants }) =
      consIf
        (dataIsPub vis)
        (nsTy, n, mkKey mid nsTy n)
        (flatMap (preludeVariant mid) variants)
    go (DNewtype { newtypePub = True, newtypeName = n, newtypeCtor = con }) =
      [(nsTy, n, mkKey mid nsTy n), (nsCtor, con, mkKey mid nsCtor con)]
    go (DTypeAlias { tyAliasPub = True, tyAliasName = n }) =
      [(nsTy, n, mkKey mid nsTy n)]
    go (DEffect pub n _ _ _ _) =
      if pub then [(nsEffect, n, mkKey mid nsEffect n)] else []
    -- A PRELUDE interface must seed `nsIface` too, or a project-local `impl Eq MyType`
    -- would find no origin for `Eq` and file its heads on `?ext` instead of joining
    -- `core<TAB>method<TAB>eq` (#1044).
    go (DInterface { pub, name, methods, ... }) =
      consIf
        pub
        (nsTy, name, mkKey mid nsTy name)
        (consIf
          pub
          (nsIface, name, mkKey mid nsIface name)
          (map (preludeMethod mid) methods))
    go (DAttrib _ inner) = go inner
    go _ = []

valEntry : HashMap String Unit ->
  String ->
  Bool ->
  String ->
  List (String, String, String)
valEntry expSet mid pub n =
  if pub || memberOfRaw expSet n then [(nsVal, n, mkKey mid nsVal n)] else []

memberOfRaw : HashMap String Unit -> String -> Bool
memberOfRaw s k = isSome (hmGet k s)

preludeVariant : String -> Variant -> List (String, String, String)
preludeVariant mid (Variant cn _) = [(nsCtor, cn, mkKey mid nsCtor cn)]

preludeMethod : String -> IfaceMethod -> (String, String, String)
preludeMethod mid m =
  let n = ifName m
  (nsMethod, n, mkKey mid nsMethod n)

consIf : Bool -> a -> List a -> List a
consIf False _ xs = xs
consIf True x xs = x :: xs

-- The scope every module starts from: `core`'s exports, then `runtime`'s.  Each
-- module reads it behind its own useEnv, so a file costs its own names only.
fillPrelude : Ctx -> Unit
fillPrelude ctx = each (bindPrelude ctx) preludeModules

bindPrelude : Ctx -> String -> Unit
bindPrelude ctx mid = match hmGetC ctx ctx.modExp mid
  None => ()
  Some rows => bindRows ctx rows

bindRows : Ctx -> List (String, String, String) -> Unit
bindRows ctx rows =
  each ((ns, l, key) => hmSetC ctx ctx.prelude (scopeSlot ns l) key) rows

-- ── the per-module driver ────────────────────────────────────────────────────
indexModule : Ctx -> String -> String -> String -> Unit
indexModule ctx mid uri src = match parseWithPositionsOpt src
  None => ()
  Some (decls, positions) => indexParsed ctx mid uri decls positions

-- The indexing half of `indexModule`, over a module that is ALREADY parsed. The
-- whole-project path parses each file once (in `topoVisit`) and indexes from
-- that parse via `processParsed`. Nothing here reads the source text, so no
-- `src` is taken.
indexParsed : Ctx -> String -> String -> List Decl -> Positions -> Unit
indexParsed ctx mid uri decls positions =
  indexAs Whole ctx mid uri decls positions []

-- How much of a module is indexed: a project's own, uses included, or a library's,
-- which is its declarations and instances (`walkSurface`).
data Depth = Whole | Surface deriving (Eq)

-- [examples] are the file's doctests as declarations (`doctestDecls`), walked for the
-- names they use; they declare nothing.
indexAs : Depth ->
  Ctx ->
  String ->
  String ->
  List Decl ->
  Positions ->
  List (Decl, DeclPos) ->
  Unit
indexAs depth ctx mid uri decls positions examples =
  let paired = zipL decls (positionsDecls positions)
  let expSet = collectPreludeValues ctx mid decls
  let ownDefs = collectDefs ctx expSet mid uri paired
  let useEnv = hmNew ()
  let aliasM = hmNew ()
  let clash = hmNew ()
  let sc = ImportScope {
    impCtx = ctx,
    impMe = mid,
    impEnv = useEnv,
    impAlias = aliasM,
    impClash = clash,
    impTrack = isSubjectIn ctx.sibs mid,
  }
  processImports sc decls (map fst examples)
  addOwnToEnv ctx useEnv clash ownDefs
  registerExports ctx mid ownDefs decls
  hmSetC ctx ctx.modules mid (useModuleIds decls)
  let w = W ctx mid uri useEnv aliasM clash
  if depth == Surface then
    walkSurface w paired
  else
    walkDecls w paired
    each (walkExample w) examples

-- A doctest's expression is code of its module's scope: the names in it are uses.
walkExample : W -> (Decl, DeclPos) -> Unit
walkExample w (d, p) =
  let ctx = ctxOf w
  ctx.span := (declPosLine p, declPosEndLine p)
  walkDeclBody w d (nameLocOf (uriOf w) p)

{- | The doctests [sources] of a file, which `doctestSources` gave, as declarations: each
   a function whose body is the example's expression at the place the file has it.  An
   example that does not parse as an expression is left out. -}
export
doctestDecls : List String -> List (Decl, DeclPos)
doctestDecls sources =
  flatMap
    (source => match parseWithPositionsOpt source
      Some (decls, positions) => zipL decls (positionsDecls positions)
      None => [])
    sources

processModules : Ctx ->
  (String -> Option String) ->
  List (String, String, List Decl) ->
  <IO> Unit
processModules ctx read xs0 = go xs0
  where
    go [] = ()
    go ((mid, path, _) :: rest) =
      let _ = match getSrc read path
        None => ()
        Some src => indexModule ctx mid path src
      go rest

-- The whole-project walk: `topoOrderModules` has already read and parsed every
-- module, so this neither reads nor parses.
processParsed : Ctx -> List (String, String, List Decl, Positions) -> Unit
processParsed _ [] = ()
processParsed ctx ((mid, path, decls, positions) :: rest) =
  indexParsed ctx mid path decls positions
  processParsed ctx rest

getSrc : (String -> <IO> Option String) -> String -> <IO> Option String
getSrc read path = match read path
  Some s => Some s
  None => match readFile path
    Ok s => Some s
    Err _ => None

newCtx : List SiblingPair -> Ctx
newCtx sibs = Ctx {
  defs = hmNew (),
  refs = hmNew (),
  occ = hmNew (),
  originOf = hmNew (),
  modExp = hmNew (),
  privOrigin = hmNew (),
  modPriv = hmNew (),
  sibs = sibs,
  tyCtors = hmNew (),
  tyOrigins = hmNew (),
  ifaceMethods = hmNew (),
  defSeen = hmNew (),
  prelude = hmNew (),
  looseIn = hmNew (),
  declared = Ref [],
  impls = Ref [],
  imports = hmNew (),
  modules = hmNew (),
  aliases = hmNew (),
  renames = hmNew (),
  spans = hmNew (),
  modLabels = hmNew (),
  recordCtors = hmNew (),
  span = Ref (0, 0),
  opCnt = Ref 0,
  fresh = Ref 0,
  scopeLog = Ref [],
  scopeReads = Ref [],
  reader = "",
}

-- [ctx] with tables of its own for what module [mid] records, and the scope of
-- [ctx].  A local's key names its module, so its number starts again here.
ownRows : Ctx -> String -> Ctx
ownRows ctx mid = { ctx |
  defs = hmNew (),
  refs = hmNew (),
  occ = hmNew (),
  defSeen = hmNew (),
  looseIn = hmNew (),
  declared = Ref [],
  impls = Ref [],
  imports = hmNew (),
  modules = hmNew (),
  aliases = hmNew (),
  renames = hmNew (),
  spans = hmNew (),
  span = Ref (0, 0),
  fresh = Ref 0,
  scopeLog = Ref [],
  scopeReads = Ref [],
  reader = mid ++ sep,
}

emptyIndex : Unit -> RefIndex
emptyIndex _ = indexOf (newCtx [])

indexOf : Ctx -> RefIndex
indexOf ctx = RefIndex {
  defs = ctx.defs,
  refs = ctx.refs,
  occ = ctx.occ,
  looseIn = ctx.looseIn,
  declared = !ctx.declared,
  impls = !ctx.impls,
  imports = ctx.imports,
  modules = ctx.modules,
  aliases = ctx.aliases,
  renames = ctx.renames,
  spans = ctx.spans,
  ops = !ctx.opCnt,
}

-- ── PUBLIC API (what the Stage-1 tools call) ─────────────────────────────────

-- Build the whole-project reference index rooted at `entry`.  `read` is the
-- editor-buffer override callback (return `None` to fall back to disk), exactly
-- as `analyzeProject`/`projectEntrySchemes` take it.  Best-effort on load error
-- (returns an empty index — Stage 1 decides how to surface a partial project).
export
buildRefIndex : (String -> Option String) ->
  String ->
  List String ->
  String ->
  String ->
  <IO> RefIndex
buildRefIndex read entry roots runtimeSrc coreSrc =
  let parseCache = Ref omEmpty
  match loadProgramFilesLocatedCached parseCache read entry roots
    Err _ => emptyIndex ()
    Ok mods =>
      let ctx = newCtx (siblingPairsOf roots mods)
      seedPrelude ctx "runtime" runtimeSrc
      seedPrelude ctx "core" coreSrc
      -- Reset the op counter after (constant-cost) prelude seeding so `riOps`
      -- measures ONLY the project-indexing work — the quantity the scaling gate
      -- grades N-vs-2N.  A large constant prelude term would otherwise drag the
      -- linear ratio below 2.0 and mask the signal.
      ctx.opCnt := 0
      processModules ctx read mods
      indexOf ctx

-- Disk-only convenience (no editor-buffer overrides) — the CLI/probe entry.
export
buildRefIndexDisk : String -> List String -> String -> String -> <IO> RefIndex
buildRefIndexDisk entry roots runtimeSrc coreSrc =
  buildRefIndex noOverride entry roots runtimeSrc coreSrc

noOverride : String -> Option String
noOverride _ = None

-- ── WHOLE-PROJECT index build (#254 Stage 1.1) ───────────────────────────────
--
-- `buildRefIndex` above is ENTRY-ROOTED: `loadProgramFilesLocatedCached` walks
-- only the clicked file's OWN imports (downward), so a references query on a
-- leaf module's definition misses every use in a file that IMPORTS it (a
-- reverse-dependent is never on the entry's own import closure). This section
-- closes that gap: enumerate every `.mdk` file under the PROJECT ROOT
-- (recursive `listDir`, F1-scoped — never descends into stdlib, which is a
-- SEPARATE root never nested under a project root) and index the FULL file set
-- instead of one entry's closure, through `processParsed` (the parsed half of
-- the SAME `indexModule` `buildRefIndex` uses). F2 (best-effort): `topoVisit`
-- drops a file that fails to read or parse, so it never reaches the
-- accumulator — one broken sibling never aborts the whole build,
-- whole-project or entry-rooted alike.
--
-- LINEARITY: `processParsed ctx mods` does the same per-file indexing work as
-- `processModules` did (one O(1) hash/push per token, per file), with no second
-- read or parse — the only new cost is the recursive
-- directory walk itself, O(#dirs + #files) with an O(1) `Ref`-list push per
-- discovered file, never a `List`-as-set/`++`-in-a-fold. Total build stays
-- O(total project tokens); see test/diff_compiler_references_scaling.sh's
-- `--project` measurement.
--
-- Module key per file: the loader's own (`canonicalPathId`), with the project
-- root as the one root, so a file discovered by directory walk gets the
-- BinderKey module prefix a sibling's `import <id>` resolves to.  The index
-- has no stdlib root and no declared dependencies: a file named like a stdlib
-- module keeps its spelling here, since the index reads no stdlib module but
-- the prelude, and a declared dependency's modules are not keyed under its
-- name.

-- Recursively enumerate every `.mdk` file under `root`, depth-first, skipping
-- dot-entries (dotfiles/dot-dirs, e.g. `.git`) — mirrors
-- `support/cli_targets.mdk`'s `collectMdkFiles`, which reports a directory it
-- cannot list. `listDir` on an entry
-- doubles as the dir/file discriminator: `Ok` = directory (recurse), `Err` =
-- a file (or unreadable — either way, no further recursion). Best-effort
-- (F2): an unlistable directory just contributes nothing, never aborts the
-- walk. O(#dirs + #files); an O(1) `Ref`-list push per file, never `++`.
--
-- DETERMINISM: `listDir` order is a filesystem/OS detail, not a language
-- guarantee — it differs across runners (this cost a merge-queue bounce,
-- #912: a golden captured on one machine's enumeration order mismatched a
-- different CI runner's). Sorted here (`list.sort`, O(N log N) — negligible
-- next to the O(N) build it feeds) so BOTH the topo-sort's tie-break among
-- independent modules AND every downstream `RefIndex` built from this list
-- are reproducible byte-for-byte regardless of the host's directory order.
enumerateMdkFiles : String -> <IO> List String
enumerateMdkFiles root = fst (enumerateWithin 1000000000 (_ => False) root)

-- `enumerateMdkFiles` over at most [limit] directory entries, without entering a
-- directory below [root] that [closed] accepts, and whether the walk saw every entry
-- of the others.
export
enumerateWithin : Int ->
  (String -> <IO> Bool) ->
  String ->
  <IO> (List String, Bool)
enumerateWithin limit closed root =
  let acc = Ref []
  let left = Ref limit
  enumerateDir closed left acc root
  (sort !acc, !left > 0)

enumerateDir : (String -> <IO> Bool) ->
  Ref Int ->
  Ref (List String) ->
  String ->
  <IO> Unit
enumerateDir closed left acc dir = match listDir dir
  Err _ => ()
  Ok entries =>
    enumerateEntries closed left acc dir (sort (dropDotEntries entries))

enumerateEntries : (String -> <IO> Bool) ->
  Ref Int ->
  Ref (List String) ->
  String ->
  List String ->
  <IO> Unit
enumerateEntries closed left acc dir xs0 = go xs0
  where
    go [] = ()
    go (name :: rest) =
      if !left > 0 then
        left := !left - 1
        enumerateOne closed left acc dir name
        go rest

enumerateOne : (String -> <IO> Bool) ->
  Ref Int ->
  Ref (List String) ->
  String ->
  String ->
  <IO> Unit
enumerateOne closed left acc dir name =
  let full = joinPath dir name
  match listDir full
    Ok _ => if not (closed full) then enumerateDir closed left acc full
    Err _ => if endsWith ".mdk" name then acc := full :: !acc

dropDotEntries : List String -> List String
dropDotEntries [] = []
dropDotEntries (n :: rest)
  | startsWith "." n = dropDotEntries rest
  | otherwise = n :: dropDotEntries rest

-- Every enumerated file paired with its loader-consistent module id.
midPathsOf : String -> <IO> List (String, String)
midPathsOf root =
  map (path => (canonicalPathId [] [root] path, path)) (enumerateMdkFiles root)

-- ── dependency-first ORDERING (the part `listDir` doesn't give you) ─────────
--
-- `processParsed`/`indexParsed` (the project path; `processModules`/`indexModule`
-- serve entry-rooted `buildRefIndex`) assume dependency-first order:
-- `registerReExports`/`processImports` look up an imported module's origin in
-- `ctx.originOf`, which is only populated once
-- THAT module has itself been indexed (`registerOwnExports`). The entry-
-- rooted loader's DFS guarantees this by construction (a module is only
-- appended to its result after every import it walked); a plain `listDir`
-- enumeration has NO such guarantee — filesystem order is arbitrary, and
-- indexing a re-exporting module (`reexport.mdk`) before the module it
-- re-exports (`defs.mdk`) SILENTLY drops the re-export (a no-op lookup miss,
-- not an error), which then makes every USE reached only through that
-- re-export land under an `?ext` (unresolved) key instead of joining the real
-- BinderKey — a real regression, reproduced and
-- caught right here. Fix: a standard multi-root, dependency-first DFS over
-- the WHOLE enumerated set (not just one entry), same shape as the loader's
-- own `visitModF` — visited-set is a `HashMap String Unit` (O(1) membership,
-- never a `List`-as-set), and an import outside the enumerated set (stdlib,
-- an unreadable sibling) is simply not followed further (F2: best-effort,
-- never fatal; a cycle is broken the same way — mark-before-recurse).
--
-- COST: this is the ONLY read and parse of each project file. It parses every
-- file here (to read its own `DUse` imports) and keeps that parse in the
-- accumulator; `processParsed` indexes from it, so nothing is parsed again. The
-- build stays O(total project tokens) (see
-- test/diff_compiler_references_scaling.sh's `--project` run).
-- The ordering pass's own hash-map ops are routed through the SAME `ctx`
-- op-counting wrappers (`hmGetC`/`hmSetC`) as the rest of the build, so this
-- cost is NOT invisible to `riOps` / the scaling gate.
directImportIds : List Decl -> List String
directImportIds [] = []
directImportIds ((DUse _ path _) :: rest) =
  let m = useModId path
  if m == "core" then directImportIds rest else m :: directImportIds rest
directImportIds ((DAttrib _ inner) :: rest) = directImportIds (inner :: rest)
directImportIds (_ :: rest) = directImportIds rest

registerMidPaths : Ctx -> HashMap String String -> List (String, String) -> Unit
registerMidPaths ctx byMid xs0 = go xs0
  where
    go [] = ()
    go ((mid, path) :: rest) =
      hmSetC ctx byMid mid path
      go rest

midsOf : List (String, String) -> List String
midsOf [] = []
midsOf ((mid, _) :: rest) = mid :: midsOf rest

topoVisitAll : Ctx ->
  (String -> <IO> Option String) ->
  (String -> String -> <IO> Option (List Decl, Positions)) ->
  HashMap String String ->
  HashMap String Unit ->
  Ref (List (String, String, List Decl, Positions)) ->
  List String ->
  <IO> Unit
topoVisitAll ctx read parse byMid visited acc xs0 = go xs0
  where
    go [] = ()
    go (mid :: rest) =
      topoVisit ctx read parse byMid visited acc mid
      go rest

-- Visit one module: mark it visited FIRST (breaks a cycle without looping),
-- then recurse into its OWN direct imports (dependency-first) before
-- appending it — a post-order DFS emit, so a dependency always lands earlier
-- in `acc` than its dependent. `mid`s outside the enumerated set (`byMid`
-- miss) or a file that fails to parse both no-op (F2: best-effort).
topoVisit : Ctx ->
  (String -> <IO> Option String) ->
  (String -> String -> <IO> Option (List Decl, Positions)) ->
  HashMap String String ->
  HashMap String Unit ->
  Ref (List (String, String, List Decl, Positions)) ->
  String ->
  <IO> Unit
topoVisit ctx read parse byMid visited acc mid = match hmGetC ctx visited mid
  Some _ => ()
  None => match hmGetC ctx byMid mid
    None => ()
    Some path =>
      hmSetC ctx visited mid ()
      match getSrc read path
        None => ()
        Some src => match parse path src
          None => ()
          Some (decls, positions) =>
            topoVisitAll
              ctx
              read
              parse
              byMid
              visited
              acc
              (directImportIds decls)
            acc := (mid, path, decls, positions) :: !acc

-- Order the whole-project file set dependency-first (see block comment
-- above). O(N) — each enumerated file is visited (read and parsed, hashed
-- twice) exactly once, regardless of how many OTHER files import it. The
-- result carries each module's parse, so indexing needs no second read.  The modules
-- named in [first] come before the rest, with what they import.
topoOrderModules : Ctx ->
  (String -> <IO> Option String) ->
  (String -> String -> <IO> Option (List Decl, Positions)) ->
  List String ->
  List (String, String) ->
  <IO> List (String, String, List Decl, Positions)
topoOrderModules ctx read parse first midPaths =
  let byMid = hmNew ()
  registerMidPaths ctx byMid midPaths
  let visited = hmNew ()
  let acc = Ref []
  topoVisitAll ctx read parse byMid visited acc (first ++ midsOf midPaths)
  reverseList !acc

-- Build the reference index over EVERY `.mdk` file under `projectRoot` — true
-- whole-project scope (see the section header above for why this differs
-- from `buildRefIndex`). `read` is the same editor-buffer override callback
-- (unsaved buffers win over disk).
export
buildRefIndexProject : (String -> Option String) ->
  String ->
  String ->
  String ->
  <IO> RefIndex
buildRefIndexProject read projectRoot runtimeSrc coreSrc =
  buildRefIndexOver
    (_path src => parseWithPositionsOpt src)
    projectRoot
    (projectSources read projectRoot)
    runtimeSrc
    coreSrc

-- One file of a project: the module id and path it is indexed under, and its text, or
-- `None` when it cannot be read.
export data ProjectSource = ProjectSource {
  psModule : String,
  psPath : String,
  psText : Option String,
} deriving (Eq)

{- | Every `.mdk` file under [projectRoot] with the text [read] or the disk has for it, in
   path order: all that `buildRefIndexOver` reads of the project. -}
export
projectSources : (String -> <FileRead> Option String) ->
  String ->
  <IO> List ProjectSource
projectSources read projectRoot =
  map
    ((mid, path) => ProjectSource {
      psModule = mid,
      psPath = path,
      psText = getSrc read path,
    })
    (midPathsOf projectRoot)

{- | The index of the project at [projectRoot] whose files are [sources].  [parse] answers
   the parse of a file's text. -}
export
buildRefIndexOver : (String -> String -> <FileRead> Option (List Decl, Positions)) ->
  String ->
  List ProjectSource ->
  String ->
  String ->
  <IO> RefIndex
buildRefIndexOver parse projectRoot sources runtimeSrc coreSrc =
  let midPaths = map (s => (s.psModule, s.psPath)) sources
  let texts = hmNew ()
  each
    (source => match source.psText
      Some text => hmSet source.psPath text texts
      None => ())
    sources
  let read path = hmGet path texts
  let ctx =
    newCtx
      (siblingPairsOf
        [projectRoot]
        (map ((mid, path) => (mid, path, [])) midPaths))
  seedPrelude ctx "runtime" runtimeSrc
  seedPrelude ctx "core" coreSrc
  -- Reset AFTER prelude seeding, same rationale as `buildRefIndex`: `riOps`
  -- must measure only the project-indexing work the scaling gate grades.
  ctx.opCnt := 0
  let mods = topoOrderModules ctx read parse [] midPaths
  processParsed ctx mods
  indexOf ctx

-- What `buildSymbolIndex` indexes.  [siExamples] answers the doctests of a project file
-- that [siParse] has parsed, as `doctestDecls` gives them.  [siRead] answers a file's text, [siParse] its
-- declarations with each import naming a module id of [siProject] or [siLibrary]
-- (`driver.loader.rekeyImports`); each is called at most once per file.  [siRoots] are
-- the search roots the ids were minted over.
--
-- The files are gone through with what each imports before it.  [siWalked] is called
-- with what a file recorded once it is indexed, which is nobody else's to change, and
-- whether it is a project's file, whose uses are in it.  [siHeld] answers what an
-- earlier build kept of a file and [siKeep] takes what this one makes; a file whose
-- kept result still holds is neither parsed nor indexed, and [siReused] is called
-- with its path in place of [siWalked].  What is kept of a file holds while its
-- imports name the modules they did, which is the caller's to know: [siHeld] answers
-- nothing for a file one of whose imports [siParse] would now key otherwise, or
-- that has another path, package or root.
public export data SymbolSources = SymbolSources {
  siRead : String -> <IO> Option String,
  siParse : String -> String -> <IO> Option (List Decl, Positions),
  siExamples : String -> List (Decl, DeclPos),
  siWalked : Bool -> RefIndex -> String -> Unit,
  siRoots : List String,
  siProject : List (String, String),
  siLibrary : List (String, String),
  siHeld : String -> <IO> Option Held,
  siKeep : String -> Held -> Unit,
  siReused : String -> Unit,
}

-- What indexing one module leaves: [ixImports] the modules it imports, [ixScope] its
-- scope writes in order, and [ixReads] each question it asked of the scope tables,
-- once, with the answer it had.
public export data Indexed = Indexed {
  ixImports : List String,
  ixScope : List ScopeWrite,
  ixReads : List (ScopeRead, Answer),
}

-- [reads] with each question once.  A module's questions are of other modules'
-- tables, which do not change while it is indexed, so the answers to one agree.
distinctReads : List (ScopeRead, Answer) -> List (ScopeRead, Answer)
distinctReads reads =
  let seen = hmNew ()
  let kept = Ref []
  each
    ((read, answer) =>
      let id = questionId read
      if isNone (hmGet id seen) then
        hmSet id () seen
        kept := (read, answer) :: !kept)
    reads
  !kept

questionId : ScopeRead -> String
questionId (ReadOrigin False slot) = "o\{slot}"
questionId (ReadOrigin True slot) = "h\{slot}"
questionId (ReadMembers False mid) = "m\{mid}"
questionId (ReadMembers True mid) = "k\{mid}"
questionId (ReadLabels mid) = "l\{mid}"
questionId (ReadTypes slot) = "t\{slot}"
questionId (ReadCtors key) = "c\{key}"
questionId (ReadMethods key) = "i\{key}"
questionId (ReadRecord key) = "r\{key}"

-- A module's result as kept: [hdText] is the digest of the text it was made from, and
-- [hdKey] that with the prelude's and with what the set of files makes of the
-- module: its id, how deep it is indexed, and the test sibling pair it is in.
public export data Held = Held {
  hdText : String,
  hdKey : String,
  hdIndexed : Indexed,
}

-- The files of one build: the digest of each text and each parse, made once.
data Plan = Plan {
  plSources : SymbolSources,
  plTexts : HashMap String String,
  plParses : HashMap String (Option (List Decl, Positions)),
}

textDigest : Plan -> String -> <IO> String
textDigest plan path = match hmGet path plan.plTexts
  Some digest => digest
  None =>
    let digest = match getSrc plan.plSources.siRead path
      Some src => hashStringHex src
      None => "?"
    hmSet path digest plan.plTexts
    digest

parseOf : Plan -> String -> <IO> Option (List Decl, Positions)
parseOf plan path = match hmGet path plan.plParses
  Some parsed => parsed
  None =>
    let parsed =
      andThen (getSrc plan.plSources.siRead path) (plan.plSources.siParse path)
    hmSet path parsed plan.plParses
    parsed

-- The modules a file imports, from what is kept of the same text when there is any.
importsOf : Plan -> String -> <IO> Option (List String)
importsOf plan path = match plan.plSources.siHeld path
  Some held if held.hdText == textDigest plan path =>
    Some held.hdIndexed.ixImports
  _ => map ((decls, _) => directImportIds decls) (parseOf plan path)

-- `topoOrderModules` over a plan: each module with its path and what it imports.
orderModules : Ctx ->
  Plan ->
  List String ->
  List (String, String) ->
  <IO> List (String, String, List String)
orderModules ctx plan first midPaths =
  let byMid = hmNew ()
  registerMidPaths ctx byMid midPaths
  let visited = hmNew ()
  let acc = Ref []
  each (orderVisit ctx plan byMid visited acc) (first ++ midsOf midPaths)
  reverseList !acc

orderVisit : Ctx ->
  Plan ->
  HashMap String String ->
  HashMap String Unit ->
  Ref (List (String, String, List String)) ->
  String ->
  <IO> Unit
orderVisit ctx plan byMid visited acc mid = match hmGetC ctx visited mid
  Some _ => ()
  None => match hmGetC ctx byMid mid
    None => ()
    Some path =>
      hmSetC ctx visited mid ()
      match importsOf plan path
        None => ()
        Some imports =>
          each (orderVisit ctx plan byMid visited acc) imports
          acc := (mid, path, imports) :: !acc

-- Index a project and the library it reads: every use in the project, and the
-- declarations and instances of the library.  `runtime` and `core` come from the
-- library too, so a prelude name has a definition.
--
-- A module is indexed into tables of its own, so what it records is a function of
-- its text, the prelude's, and the answers the scope tables gave it.  It is kept with
-- those, and not indexed again while the texts are the same and the tables answer
-- as they did.
export
buildSymbolIndex : SymbolSources -> <IO> Unit
buildSymbolIndex srcs =
  let ctx =
    newCtx
      (siblingPairsOf
        srcs.siRoots
        (map ((mid, path) => (mid, path, [])) srcs.siProject))
  let library = hmNew ()
  each ((mid, _) => hmSetC ctx library mid ()) srcs.siLibrary
  let plan = Plan { plSources = srcs, plTexts = hmNew (), plParses = hmNew () }
  let roles = hmNew ()
  each
    (pair =>
      hmSetC ctx roles pair.spSubject "subject"
      hmSetC ctx roles pair.spSibling "sibling of \{pair.spSubject}")
    ctx.sibs
  let mods =
    orderModules ctx plan ["runtime", "core"] (srcs.siLibrary ++ srcs.siProject)
  -- `core` and `runtime` use each other's names, so both are in scope before either
  -- is walked.
  each (seedScope ctx plan mods) preludeModules
  let prelude = join " " (map (preludeDigest plan mods) preludeModules)
  each (indexFile ctx plan library roles prelude) mods

preludeModules : List String
preludeModules = ["core", "runtime"]

pathOf : List (String, String, List String) -> String -> Option String
pathOf mods wanted =
  map ((_, path, _) => path) (find ((mid, _, _) => mid == wanted) mods)

preludeDigest : Plan ->
  List (String, String, List String) ->
  String ->
  <IO> String
preludeDigest plan mods wanted = match pathOf mods wanted
  Some path => textDigest plan path
  None => "-"

seedScope : Ctx ->
  Plan ->
  List (String, String, List String) ->
  String ->
  <IO> Unit
seedScope ctx plan mods wanted =
  match andThen (pathOf mods wanted) (parseOf plan)
    None => ()
    Some (decls, _) =>
      let inScope = collectPreludeValues ctx wanted decls
      each (noteValue ctx inScope) decls
      bindRows ctx (preludeDefEntries inScope wanted decls)

-- Every module is compiled with the prelude's declarations, so one the prelude keeps
-- to itself is in scope there too.
noteValue : Ctx -> HashMap String Unit -> Decl -> Unit
noteValue ctx s d = match bareDecl d
  DFunDef _ name _ _ _ _ => hmSetC ctx s name ()
  _ => ()

-- A module is done after the modules it imports, so the tables hold then what they
-- would in a build from nothing, and a kept result whose questions they answer as
-- before is the result indexing would give.  A module of an import cycle is done
-- before one it imports, which answers it nothing then.
--
-- The tables say nothing of three things a result also follows from: the module's
-- id, whether it is indexed as a library's, and its test sibling pair ([roles]),
-- since a module with a sibling records the names it keeps to itself.  Those are in
-- the key a result is kept under.
indexFile : Ctx ->
  Plan ->
  HashMap String Unit ->
  HashMap String String ->
  String ->
  (String, String, List String) ->
  <IO> Unit
indexFile ctx plan library roles prelude (mid, path, imports) =
  let srcs = plan.plSources
  let text = textDigest plan path
  let depth = if isSome (hmGetC ctx library mid) then Surface else Whole
  let shape = if depth == Whole then "whole" else "surface"
  let role = optionOr "" (hmGetC ctx roles mid)
  let key = "\{text} \{prelude} \{mid} \{shape} \{role}"
  let isPrelude = any (== mid) preludeModules
  let fresh (decls, positions) =
    let own = ownRows ctx mid
    let examples = if depth == Whole then srcs.siExamples path else []
    indexAs depth own mid path decls positions examples
    if isPrelude then fillPrelude ctx
    srcs.siWalked (depth == Whole) (indexOf own) path
    let made = Indexed {
      ixImports = imports,
      ixScope = reverseList !own.scopeLog,
      ixReads = distinctReads !own.scopeReads,
    }
    srcs.siKeep path Held { hdText = text, hdKey = key, hdIndexed = made }
  let answered (read, was) = answerNow ctx read == was
  match srcs.siHeld path
    Some held if held.hdKey == key
      && not isPrelude
      && all answered held.hdIndexed.ixReads =>
      each (applyScope ctx) held.hdIndexed.ixScope
      srcs.siReused path
    _ => each fresh (toList (parseOf plan path))

-- Disk-only convenience (no editor-buffer overrides) — the CLI/probe entry.
export
buildRefIndexProjectDisk : String -> String -> String -> <IO> RefIndex
buildRefIndexProjectDisk projectRoot runtimeSrc coreSrc =
  buildRefIndexProject noOverride projectRoot runtimeSrc coreSrc

-- EVERY definition site of a binder; `[]` if it is not defined inside the
-- project.  Usually one, but a MULTI-CLAUSE top-level function has one per clause
-- head (#964) and an interface METHOD has one per impl clause head on top of its
-- declaration (#1002) — all under the same key (see the module header).
-- Duplicate-free by construction (`pushDef`).  O(#def sites for the key), never
-- project-sized.
--
-- ORDER is RECORD order, which is source order for the clause heads of one
-- function but interface-declaration-then-impl-heads for a method (the def pass
-- runs over a module before the body walk does, and modules are indexed
-- dependency-first).  It is deterministic, but a caller that needs positional
-- order must sort — `ordered` (compiler/tools/agent_symbols.mdk) sorts by
-- (path, line, col) before emitting, which is why the tool output is stable.
--
-- There is deliberately NO single-site `defOf` companion.  It had zero callers,
-- and the shorter, more obvious name returning ONE head is exactly the footgun
-- that produced #964 — a caller that genuinely wants one location should say so
-- at the call site rather than reach for the name that looks like the default.
export
defsOf : RefIndex -> String -> List (String, Loc)
defsOf idx key = match hmGet key idx.defs
  Some r => reverseList !r
  None => []

-- Every use site of a binder, in source order.  O(#uses).
export
usesOf : RefIndex -> String -> List (String, Loc)
usesOf idx key = match hmGet key idx.refs
  Some r => reverseList !r
  None => []

-- The binder referenced/defined at (uri, line, col).  O(size of THAT file) — a
-- scan of one file's occurrences, independent of project size.  `line` is
-- 1-based, `col` 0-based (the `Loc` convention).
export
binderAt : RefIndex -> String -> Int -> Int -> Option String
binderAt idx uri line col = do
  r <- hmGet uri idx.occ
  scanOcc line col !r

scanOcc : Int -> Int -> List (Loc, String) -> Option String
scanOcc line col xs0 = go xs0
  where
    go [] = None
    go ((loc, key) :: rest)
      | locContains loc line col = Some key
      | otherwise = go rest

-- (1-based startLine, 0-based startCol, 1-based endLine, 0-based endCol) contains
-- a (1-based line, 0-based col) point.
locContains : Loc -> Int -> Int -> Bool
locContains (Loc _ sl sc el ec) line col
  | line < sl = False
  | line > el = False
  | line == sl && col < sc = False
  | line == el && col > ec = False
  | otherwise = True

-- Total O(1) build-op count (hash gets/sets + list pushes) — the perf-gate
-- signal.  Linear build ⇒ this ~doubles when the project doubles.
export
riOps : RefIndex -> Int
riOps idx = idx.ops

-- All indexed binder keys (defs).  For probes / Stage-1 enumeration.  O(#defs).
export
allDefKeys : RefIndex -> List String
allDefKeys idx = hmKeys idx.defs

-- Count of use sites recorded for a key.  O(#uses).
export
usesCount : RefIndex -> String -> Int
usesCount idx key = listLength (usesOf idx key)

-- The number of occurrences a `binderAt` on `uri` would scan (that file's own
-- occurrence-list length).  This is the exact work a query does — a per-query
-- re-walk would grow with the whole project; a correct index keeps it O(clicked
-- file).  The scaling gate holds this FLAT as project size grows.
export
occCountFor : RefIndex -> String -> Int
occCountFor idx uri = match hmGet uri idx.occ
  Some r => listLength !r
  None => 0

-- ── tiny local list helpers (no stdlib list import needed) ───────────────────
reverseList : List a -> List a
reverseList xs = reverseGo xs []

reverseGo : List a -> List a -> List a
reverseGo [] acc = acc
reverseGo (x :: xs) acc = reverseGo xs (x :: acc)

listLength : List a -> Int
listLength xs = lengthGo xs 0

lengthGo : List a -> Int -> Int
lengthGo [] n = n
lengthGo (_ :: xs) n = lengthGo xs (n + 1)

joinDotL : List String -> String
joinDotL [] = ""
joinDotL [x] = x
joinDotL (x :: rest) = "\{x}.\{joinDotL rest}"

splitLastL : List a -> Option (List a, a)
splitLastL [] = None
splitLastL [x] = Some ([], x)
splitLastL (x :: rest) = map ((pre, last) => (x :: pre, last)) (splitLastL rest)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "implIfaceLoc" false) (mem "patAnnotTys" false) (mem "variantName" false) (mem "Loc" true) (mem "Ty" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "GuardArm" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLoc" false) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "SiblingPair" true) (mem "FieldAssign" true) (mem "Constraint" true) (mem "Require" true) (mem "Super" true) (mem "DeriveRef" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "KindAnn" true) (mem "Attr" true) (mem "ExternBind" true) (mem "OpPlace" true) (mem "Section" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "DeclPos" false) (mem "Positions" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "siblingPairsOf" false) (mem "loadProgramFilesLocatedCached" false) (mem "canonicalPathId" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "qualifierAliases" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "carriedRows" false) (mem "explicitOverWild" false) (mem "importPathOf" false) (mem "useModId" false) (mem "useModuleIds" false) (mem "viewFor" false) (mem "isSubjectIn" false) (mem "ExportView" true))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "sort" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys"))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig false "sep" (TyCon "String"))
(DFunDef false "sep" () (ELit (LString "\t")))
(DTypeSig true "nsVal" (TyCon "String"))
(DFunDef false "nsVal" () (ELit (LString "val")))
(DTypeSig true "nsTy" (TyCon "String"))
(DFunDef false "nsTy" () (ELit (LString "ty")))
(DTypeSig true "nsCtor" (TyCon "String"))
(DFunDef false "nsCtor" () (ELit (LString "ctor")))
(DTypeSig true "nsField" (TyCon "String"))
(DFunDef false "nsField" () (ELit (LString "field")))
(DTypeSig true "nsMethod" (TyCon "String"))
(DFunDef false "nsMethod" () (ELit (LString "method")))
(DTypeSig false "nsIface" (TyCon "String"))
(DFunDef false "nsIface" () (ELit (LString "iface")))
(DTypeSig true "nsEffect" (TyCon "String"))
(DFunDef false "nsEffect" () (ELit (LString "effect")))
(DTypeSig true "nsInert" (TyCon "String"))
(DFunDef false "nsInert" () (ELit (LString "inert")))
(DTypeSig false "inertKey" (TyCon "String"))
(DFunDef false "inertKey" () (EApp (EApp (EApp (EVar "mkKey") (ELit (LString ""))) (EVar "nsInert")) (ELit (LString ""))))
(DTypeSig false "scopeSlot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "scopeSlot" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "mkKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "mkKey" ((PVar "modId") (PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "modId") (EVar "sep")) (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "extKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "extKey" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext")) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ns"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DData Public "RefIndex" () ((variant "RefIndex" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "impls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "ops" (TyCon "Int"))))) ())
(DData Public "LooseUse" () ((variant "LooseUse" (ConNamed (field "luKey" (TyCon "String")) (field "luName" (TyCon "String")) (field "luUri" (TyCon "String")) (field "luFirst" (TyCon "Int")) (field "luLast" (TyCon "Int")) (field "luAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "luBinder" (TyCon "Bool"))))) ())
(DData Public "DeclForm" () ((variant "FormSignature" (ConPos)) (variant "FormInterface" (ConPos)) (variant "FormPlain" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DeclForm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FormSignature") (PCon "FormSignature")) () (EVar "True")) (arm (PTuple (PCon "FormInterface") (PCon "FormInterface")) () (EVar "True")) (arm (PTuple (PCon "FormPlain") (PCon "FormPlain")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Declared" () ((variant "Declared" (ConNamed (field "dcKey" (TyCon "String")) (field "dcNs" (TyCon "String")) (field "dcName" (TyCon "String")) (field "dcModule" (TyCon "String")) (field "dcOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcUri" (TyCon "String")) (field "dcLoc" (TyCon "Loc")) (field "dcExact" (TyCon "Bool")) (field "dcPublic" (TyCon "Bool")) (field "dcForm" (TyCon "DeclForm")) (field "dcFirst" (TyCon "Int")) (field "dcLast" (TyCon "Int"))))) ())
(DData Public "ImplSite" () ((variant "ImplSite" (ConNamed (field "isIface" (TyCon "String")) (field "isTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "isUri" (TyCon "String")) (field "isLoc" (TyCon "Loc")) (field "isMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (field "isDerived" (TyCon "Bool")) (field "isFirst" (TyCon "Int")) (field "isLast" (TyCon "Int"))))) ())
(DData Private "Ctx" () ((variant "Ctx" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "originOf" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modExp" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))) (field "privOrigin" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modPriv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))) (field "sibs" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "tyCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "tyOrigins" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "ifaceMethods" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "defSeen" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "prelude" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Declared")))) (field "impls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ImplSite")))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "modLabels" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "recordCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "span" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "opCnt" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "fresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scopeLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ScopeWrite")))) (field "scopeReads" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))) (field "reader" (TyCon "String"))))) ())
(DData Public "ScopeWrite" () ((variant "TypeCtors" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (variant "InterfaceMethods" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "RecordCtor" (ConPos (TyCon "String"))) (variant "EffectLabel" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "TypeOrigin" (ConPos (TyCon "String") (TyCon "String"))) (variant "Origin" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String"))) (variant "Member" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "scope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "scope" ((PVar "ctx") (PVar "write")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeLog")) (EBinOp "::" (EVar "write") (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeLog"))))) (DoExpr (EApp (EApp (EVar "applyScope") (EVar "ctx")) (EVar "write")))))
(DData Public "ScopeRead" () ((variant "ReadOrigin" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadMembers" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadLabels" (ConPos (TyCon "String"))) (variant "ReadTypes" (ConPos (TyCon "String"))) (variant "ReadCtors" (ConPos (TyCon "String"))) (variant "ReadMethods" (ConPos (TyCon "String"))) (variant "ReadRecord" (ConPos (TyCon "String")))) ())
(DData Public "Answer" () ((variant "GotKey" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "GotRows" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))) (variant "GotPairs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "GotNames" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "GotFlag" (ConPos (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "Answer")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GotKey" (PVar "$der$a0")) (PCon "GotKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotRows" (PVar "$der$a0")) (PCon "GotRows" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotPairs" (PVar "$der$a0")) (PCon "GotPairs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotNames" (PVar "$der$a0")) (PCon "GotNames" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotFlag" (PVar "$der$a0")) (PCon "GotFlag" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "answerNow" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyCon "Answer"))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadOrigin" (PVar "hidden") (PVar "slot"))) (EApp (EVar "GotKey") (EApp (EApp (EVar "hmGet") (EVar "slot")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMembers" (PVar "hidden") (PVar "mid"))) (EApp (EVar "GotRows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadLabels" (PVar "mid"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EFieldAccess (EVar "ctx") "modLabels")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadTypes" (PVar "slot"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadCtors" (PVar "key"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "tyCtors")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMethods" (PVar "key"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "ifaceMethods")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadRecord" (PVar "key"))) (EApp (EVar "GotFlag") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "recordCtors")))))
(DTypeSig false "originTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))
(DFunDef false "originTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "privOrigin") (EFieldAccess (EVar "ctx") "originOf")))
(DTypeSig false "memberTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "memberTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "modPriv") (EFieldAccess (EVar "ctx") "modExp")))
(DTypeSig false "noteRead" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyFun (TyCon "Answer") (TyCon "Unit")))))
(DFunDef false "noteRead" ((PVar "ctx") (PVar "read") (PVar "answer")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeReads")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeReads")))))
(DTypeSig false "elsewhere" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "elsewhere" ((PVar "ctx") (PVar "key")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EFieldAccess (EVar "ctx") "reader")) (EVar "key")))))
(DTypeSig false "originIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "originIn" ((PVar "ctx") (PVar "hidden") (PVar "slot")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadOrigin") (EVar "hidden")) (EVar "slot"))) (EApp (EVar "GotKey") (EVar "found"))) (ELit LUnit))) (DoExpr (EVar "found"))))
(DTypeSig false "membersIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "membersIn" ((PVar "ctx") (PVar "hidden") (PVar "mid")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadMembers") (EVar "hidden")) (EVar "mid"))) (EApp (EVar "GotRows") (EVar "rows"))) (ELit LUnit))) (DoExpr (EVar "rows"))))
(DTypeSig false "labelsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "labelsIn" ((PVar "ctx") (PVar "mid")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadLabels") (EVar "mid"))) (EApp (EVar "GotPairs") (EVar "labels"))) (ELit LUnit))) (DoExpr (EVar "labels"))))
(DTypeSig false "typesIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typesIn" ((PVar "ctx") (PVar "slot")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadTypes") (EVar "slot"))) (EApp (EVar "GotNames") (EVar "keys"))) (ELit LUnit))) (DoExpr (EVar "keys"))))
(DTypeSig false "ctorsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadCtors") (EVar "key"))) (EApp (EVar "GotNames") (EVar "ctors"))) (ELit LUnit))) (DoExpr (EVar "ctors"))))
(DTypeSig false "methodsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "methodsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadMethods") (EVar "key"))) (EApp (EVar "GotPairs") (EVar "methods"))) (ELit LUnit))) (DoExpr (EVar "methods"))))
(DTypeSig false "takesFields" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "takesFields" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadRecord") (EVar "key"))) (EApp (EVar "GotFlag") (EVar "named"))) (ELit LUnit))) (DoExpr (EVar "named"))))
(DTypeSig false "applyScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeCtors" (PVar "key") (PVar "ctors"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")) (EVar "ctors")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "InterfaceMethods" (PVar "key") (PVar "methods"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")) (EVar "methods")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "RecordCtor" (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")) (ELit LUnit)))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "EffectLabel" (PVar "mid") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "name") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeOrigin" (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Origin" (PVar "hidden") (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot")) (EVar "key")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Member" (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "perMod") (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "ns") (EVar "name") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid"))))))))
(DData Private "W" () ((variant "W" (ConPos (TyCon "Ctx") (TyCon "String") (TyCon "String") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "bump" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "bump" ((PVar "ctx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 1)))))
(DTypeSig false "hmGetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "hmGetC" ((PVar "ctx") (PVar "m") (PVar "k")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "m")))))
(DTypeSig false "hmSetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyFun (TyVar "v") (TyCon "Unit"))))))
(DFunDef false "hmSetC" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "k")) (EVar "v")) (EVar "m")))))
(DTypeSig false "nextFresh" (TyFun (TyCon "Ctx") (TyCon "Int")))
(DFunDef false "nextFresh" ((PVar "ctx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "fresh")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")))))
(DTypeSig false "withUri" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withUri" ((PVar "uri") (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))
(DTypeSig false "dummyLoc" (TyFun (TyCon "String") (TyCon "Loc")))
(DFunDef false "dummyLoc" ((PVar "uri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "headIsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "headIsUpper" ((PVar "s")) (EMatch (EApp (EApp (EVar "arrayGet") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "isUpper") (EVar "c"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "patBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "patBinders" (PWild (PCon "PVar" (PVar "x") (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (EListLit) (EListLit (ETuple (EVar "x") (EVar "l")))))
(DFunDef false "patBinders" (PWild (PCon "PWild")) (EListLit))
(DFunDef false "patBinders" (PWild (PCon "PLit" PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "a")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "b"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EVar "l")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" (PWild (PCon "PRng" PWild PWild PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EApp (EVar "recFieldBinders") (EVar "fb"))) (EVar "fields")))
(DFunDef false "patBinders" ((PVar "fb") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig false "recFieldBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "recFieldBinders" (PWild (PCon "RecPatField" (PVar "name") (PVar "l") PWild (PCon "None"))) (EListLit (ETuple (EVar "name") (EVar "l"))))
(DFunDef false "recFieldBinders" ((PVar "fb") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig false "letBindSite" (TyFun (TyCon "Loc") (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "letBindSite" ((PVar "loc") (PCon "LetBind" (PVar "n") PWild (PVar "site") PWild)) (ETuple (EVar "n") (EApp (EApp (EVar "realLocOr") (EVar "loc")) (EVar "site"))))
(DTypeSig false "realLocOr" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "realLocOr" ((PVar "fb") (PAs "l" (PCon "Loc" PWild (PVar "line") PWild PWild PWild))) (EIf (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EVar "l") (EVar "fb")))
(DTypeSig false "endToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "endToken" ((PVar "name") (PCon "Loc" (PVar "uri") PWild PWild (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "el")) (EBinOp "-" (EVar "ec") (EApp (EVar "stringLength") (EVar "name")))) (EVar "el")) (EVar "ec")))
(DTypeSig false "headToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "headToken" ((PVar "name") (PCon "Loc" (PVar "uri") (PVar "sl") (PVar "sc") PWild PWild)) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "sl")) (EBinOp "-" (EVar "end") (EApp (EVar "stringLength") (EApp (EVar "lastSegment") (EVar "name"))))) (EVar "sl")) (EVar "end")))))
(DTypeSig false "lastSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastSegment" ((PVar "name")) (EMatch (EApp (EVar "splitLastL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple PWild (PVar "bare"))) () (EVar "bare")) (arm (PCon "None") () (EVar "name"))))
(DTypeSig false "lookupScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupScope" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "frame") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "assocFind") (EVar "ctx")) (EVar "n")) (EVar "frame")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "assocFind" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "assocFind" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "recordDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig false "recordRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig false "recordLoose" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordLoose" ((PVar "w") (PVar "key") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig false "pushLoose" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Bool") (TyCon "Unit")))))))
(DFunDef false "pushLoose" ((PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild) (PVar "key") (PVar "name") (PVar "at") (PVar "isBinder")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EVar "ctx") "span"))) (DoLet false false (PVar "use") (ERecordCreate "LooseUse" ((fa "luKey" (EVar "key")) (fa "luName" (EApp (EVar "lastSegment") (EVar "name"))) (fa "luUri" (EVar "uri")) (fa "luFirst" (EVar "first")) (fa "luLast" (EVar "last")) (fa "luAt" (EVar "at")) (fa "luBinder" (EVar "isBinder"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "looseIn")) (EVar "uri")) (EVar "use")))))
(DTypeSig false "recordInert" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordInert" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "inertKey")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig false "pushRow" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyCon "Unit"))))))
(DFunDef false "pushRow" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (EApp (EVar "Ref") (EListLit (EVar "row")))))))
(DTypeSig false "recordUse" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordUse" ((PVar "w") (PVar "ns") (PVar "name") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "ns")) (EVar "name"))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClash") (EVar "w")) (EVar "ns")) (EVar "name")) (EVar "loc")))))
(DTypeSig false "recordClash" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordClash" ((PAs "w" (PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild)) (PVar "ns") (PVar "name") (PVar "loc")) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc"))) (EApp (EApp (EApp (EVar "clashKeys") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "clashKeys" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clashKeys" ((PAs "w" (PCon "W" (PVar "ctx") PWild PWild PWild PWild (PVar "clash"))) (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLastL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare")))) (arm PWild () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "clash")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name")))))))
(DTypeSig false "pushDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "defSiteId") (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDefFresh") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))))))))
(DTypeSig false "pushDefFresh" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDefFresh" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig false "defSiteId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))
(DFunDef false "defSiteId" ((PVar "key") (PVar "uri") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig false "pushRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig false "pushOcc" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushOcc" ((PVar "ctx") (PVar "uri") (PVar "loc") (PVar "key")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "loc") (EVar "key")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "loc") (EVar "key"))))))))
(DTypeSig false "resolveIn" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "resolveIn" ((PVar "w") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "extKey") (EVar "ns")) (EVar "name")))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "lookupIn" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupIn" ((PAs "w" (PCon "W" (PVar "ctx") PWild PWild (PVar "useEnv") PWild PWild)) (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLastL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EApp (EApp (EVar "qualifiedKey") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare"))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "useEnv")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "prelude")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))))))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "qualifiedKey" ((PVar "w") (PVar "nss") (PVar "q") (PVar "bare")) (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EVar "nss")) (EVar "q")) (EVar "bare")) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Some") (EVar "key"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "qualifiedKeys" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "qualifiedKeys" ((PCon "W" (PVar "ctx") (PVar "me") PWild PWild (PVar "aliasM") PWild) (PVar "nss") (PVar "q") (PVar "bare")) (EBlock (DoLet false true (PVar "keyIn") (ELam ((PVar "m")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "m")) (EVar "ns")) (EVar "bare")))) (EVar "nss")))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EVar "keyIn")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "aliasM")) (EVar "q"))))))))
(DTypeSig false "resolveIface" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "resolveIface" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsIface")) (EVar "name")))
(DTypeSig false "ifaceModId" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceModId" ((PVar "w") (PVar "ifaceName")) (EApp (EVar "keyModId") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "ifaceName"))))
(DTypeSig false "keyModId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyModId" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") PWild) () (EVar "mid")) (arm (PList) () (EVar "k"))))
(DTypeSig false "walkExpr" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" (PWild PWild PWild (PCon "EVar" (PLit (LString "_")))) (ELit LUnit))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVar" (PVar "n"))) (EIf (EApp (EVar "headIsUpper") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EApp (EApp (EVar "upperNamespace") (EVar "w")) (EVar "n"))) (EVar "n")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "n"))) (EVar "curLoc"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "lookupScope") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "n")) (EVar "scope")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "curLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsVal")) (EVar "n")) (EVar "curLoc")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "e2")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "map") (EApp (EVar "letBindSite") (EVar "curLoc"))) (EVar "binds")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EFieldAccess" (PVar "e0") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "walkFieldAccess") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")) (EVar "f")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "walkGuardArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "e0") (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "con")) (EApp (EApp (EVar "headToken") (EVar "con")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EMapLit" (PVar "name") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ESetLit" (PVar "name") (PVar "es"))) (EBlock (DoExpr (EIf (EApp (EApp (EApp (EVar "isRecordBrace") (EVar "w")) (EVar "name")) (EVar "es")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordPunLabel") (EVar "w"))) (EVar "es")))) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "es")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EBinOp" (PVar "op") PWild PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EUnOp" (PVar "op") PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "unaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "ESection" (PVar "s")))) (EBlock (DoExpr (EApp (EApp (EVar "recordSection") (EVar "w")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "recordSection" (TyFun (TyCon "W") (TyFun (TyCon "Section") (TyCon "Unit"))))
(DFunDef false "recordSection" ((PVar "w") (POr (PCon "SecBare" (PVar "op") (PVar "at")) (PCon "SecRight" (PVar "op") PWild (PVar "at")) (PCon "SecLeft" PWild (PVar "op") (PVar "at")))) (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at")))
(DTypeSig true "binaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "binary"))) (EVar "op")))
(DTypeSig true "unaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "unary"))) (EVar "op")))
(DTypeSig false "recordOperator" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordOperator" ((PVar "w") (PVar "key") (PVar "at")) (EApp (EApp (EApp (EApp (EVar "pushRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "at")))
(DTypeSig false "upperNamespace" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "upperNamespace" ((PVar "w") (PVar "n")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "n"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EVar "nsVal") (EVar "nsCtor")))
(DTypeSig false "isRecordBrace" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "isRecordBrace" ((PVar "w") (PVar "name") (PVar "es")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "es"))) (EApp (EApp (EVar "all") (EVar "isNameExpr")) (EVar "es"))) (EApp (EApp (EApp (EVar "option'") (EVar "False")) (EApp (EVar "takesFields") (EApp (EVar "ctxOf") (EVar "w")))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "name")))))
(DTypeSig false "option'" (TyFun (TyVar "b") (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "b")))))
(DFunDef false "option'" ((PVar "fallback") (PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "x"))))
(DTypeSig false "isNameExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNameExpr" ((PVar "e")) (EApp (EVar "isSome") (EApp (EVar "nameExpr") (EVar "e"))))
(DTypeSig false "nameExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "nameExpr" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "loc"))))
(DFunDef false "nameExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" (PWild) (EVar "None"))
(DTypeSig false "recordPunLabel" (TyFun (TyCon "W") (TyFun (TyCon "Expr") (TyCon "Unit"))))
(DFunDef false "recordPunLabel" ((PVar "w") (PVar "e")) (EMatch (EApp (EVar "nameExpr") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "loc"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "Some") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))) (EVar "False"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "walkFieldAccess" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "walkFieldAccess" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e0") (PVar "f")) (EMatch (EApp (EApp (EVar "qualifierOf") (EVar "w")) (EApp (EVar "peelLoc") (EVar "e0"))) (arm (PCon "Some" (PVar "q")) () (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "nsVal") (EVar "nsMethod"))) (EVar "q")) (EVar "f")) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (arm (PCons (PVar "key") (PVar "others")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EVar "key")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "pushOcc") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc"))) (EVar "others"))) (arm (PCon "None") () (ELit LUnit)))))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))))
(DTypeSig false "recordMember" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "recordMember" ((PVar "w") (PVar "key") (PVar "f") (PVar "end")) (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EVar "end")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc")))))
(DTypeSig false "memberToken" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "memberToken" ((PVar "w") (PVar "f") (PVar "end")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EApp (EVar "uriOf") (EVar "w"))) (EVar "line")) (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "line")) (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EVar "end")))
(DTypeSig false "exprEnd" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "exprEnd" ((PCon "ELoc" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EApp (EVar "Some") (ETuple (EVar "el") (EVar "ec"))))
(DFunDef false "exprEnd" ((PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EVar "line") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EApp (EVar "exprEnd") (EVar "e"))))
(DFunDef false "exprEnd" (PWild) (EVar "None"))
(DTypeSig false "qualifierOf" (TyFun (TyCon "W") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "qualifierOf" (PWild (PCon "EVar" (PVar "a"))) (EIf (EApp (EVar "headIsUpper") (EVar "a")) (EApp (EVar "Some") (EVar "a")) (EVar "None")))
(DFunDef false "qualifierOf" (PWild PWild) (EVar "None"))
(DTypeSig false "peelLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "peelLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PVar "e")) (EVar "e"))
(DTypeSig false "walkEach" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Unit"))))))
(DFunDef false "walkEach" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "e") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkFields" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit"))))))
(DFunDef false "walkFields" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "f") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EMatch (ETuple (EApp (EVar "nameExpr") (EVar "e")) (EVar "e")) (arm (PTuple (PCon "Some" (PTuple (PVar "x") PWild)) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "f")))) (EBlock (DoExpr (EApp (EApp (EVar "recordPunLabel") (EVar "w")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))) (arm (PTuple PWild (PCon "ERecordUpdate" (PCon "EFieldAccess" PWild PWild PWild) (PVar "inner") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit"))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "scope") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PCon "PVar" (PVar "x") PWild PWild) (PVar "e")) (PCons (PCon "DoLet" (PCon "False") (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild PWild)) (PCon "EAnnot" (PCon "EVar" (PVar "z")) (PVar "ty")) PWild) (PVar "rest")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EVar "x") (EVar "z"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat"))) (EVar "scope"))) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoLet false false (PVar "rhsScope") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "rhsScope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "x"))) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "localOrValue" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "localOrValue" ((PVar "w") (PVar "scope") (PVar "n")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EApp (EApp (EApp (EVar "lookupScope") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "n")) (EVar "scope"))))
(DTypeSig false "walkArms" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit"))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuardArms" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Unit"))))))
(DFunDef false "walkGuardArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuards" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "walkGuards" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "walkBinds" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))))
(DFunDef false "walkBinds" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLaterHeads") (EVar "w")) (EVar "scope")) (EVar "n")) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "clauses"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "recordLaterHeads" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "recordLaterHeads" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "recordLaterHeads" ((PVar "w") (PVar "scope") (PVar "n") (PCons PWild (PVar "later"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "each") (ELam (PWild) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "n")))) (EVar "later")))))
(DTypeSig false "walkClauses" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkPat" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "walkPat" ((PVar "w") (PVar "curLoc") (PVar "p")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc"))) (EApp (EVar "patAnnotTys") (EVar "p")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))
(DTypeSig false "walkPatNames" (TyFun (TyCon "W") (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "walkPatNames" (PWild (PCon "PVar" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PWild")) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PLit" PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PRng" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "b")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAnn" (PVar "p") PWild)) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PCon" (PVar "c") PWild (PVar "ps")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DTypeSig false "recordPatHead" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordPatHead" ((PVar "w") (PVar "loc") (PVar "c")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "c")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "c"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))))
(DTypeSig false "walkFieldPat" (TyFun (TyCon "W") (TyFun (TyCon "RecPatField") (TyCon "Unit"))))
(DFunDef false "walkFieldPat" ((PVar "w") (PCon "RecPatField" (PVar "f") (PVar "loc") PWild (PVar "pat"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (DoLet false false (PVar "token") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EApp (EApp (EVar "headToken") (EVar "f")) (EVar "loc")))) (DoLet false false (PVar "known") (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0)))) (DoExpr (EMatch (EVar "pat") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "f")) (EIf (EVar "known") (EApp (EVar "Some") (EVar "token")) (EVar "None"))) (EVar "False"))) (arm (PCon "Some" (PVar "p")) () (EBlock (DoExpr (EIf (EVar "known") (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "token")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))))))
(DTypeSig false "startLineOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startLineOf" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig false "walkTy" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Ty") (TyCon "Unit")))))
(DFunDef false "walkTy" ((PVar "w") (PVar "curLoc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "TyCon" ((rf "tyConName" (PVar "name")) (rf "tyConLoc" (PVar "mloc"))) false)) (EMatch (EVar "mloc") (arm PWild ((GBool (EApp (EVar "isTupleHead") (EVar "name")))) (ELit LUnit)) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "name"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))) (EVar "name"))))) (clause ((PCon "TyVar" (PVar "a"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "a"))) (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EVar "ts"))) (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "c") "constraintHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EFieldAccess (EVar "c") "constraintArgs")))))) (EVar "cs"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyNamed" (PVar "label") (PVar "t") (PVar "domain"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkEffect") (EVar "w"))) (EApp (EVar "toList") (EVar "domain")))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))))) (clause ((PCon "TyAuth" (PVar "terms") PWild)) (EApp (EApp (EVar "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "isTupleHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleHead" ((PVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "__tuple"))) (EVar "name")))
(DTypeSig false "walkEffect" (TyFun (TyCon "W") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "walkEffect" ((PVar "w") (PRec "EffAtomTy" ((rf "eatLabel" None) (rf "eatLoc" None) (rf "eatParam" None)) true)) (EBlock (DoExpr (EMatch (EVar "eatLoc") (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel"))) (EVar "eatLabel"))) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel")) (EApp (EApp (EVar "headToken") (EVar "eatLabel")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "eatParam")))))
(DTypeSig false "walkTerm" (TyFun (TyCon "W") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))
(DFunDef false "walkTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild))) (ELit LUnit))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPIn" (PVar "l") PWild PWild)) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "l"))) (EVar "l")))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "n")))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "value")))))) (EVar "axes")))
(DTypeSig false "walkTyParams" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit")))))
(DFunDef false "walkTyParams" ((PVar "w") (PVar "names") (PVar "kinds")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "names"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkKind") (EVar "w"))) (EApp (EApp (EVar "flatMap") (EVar "toList")) (EVar "kinds"))))))
(DTypeSig false "walkKind" (TyFun (TyCon "W") (TyFun (TyCon "KindAnn") (TyCon "Unit"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindType")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Type"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindEffect")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Effect"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindAuthority" (PVar "label") PWild PWild (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Authority")))) (DoExpr (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "label")) (EApp (EApp (EVar "endToken") (EVar "label")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "label"))) (EVar "label")))))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "b")))))
(DTypeSig false "recordIfaceMention" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordIfaceMention" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "name")))) (EVar "name")))
(DTypeSig false "walkTys" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))
(DFunDef false "walkTys" ((PVar "w") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "t") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mkNamedFrame" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkNamedFrame" ((PVar "w") (PVar "binds")) (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EListLit)) (EVar "binds")))
(DTypeSig false "mkNamedFrameGo" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "mkNamedFrameGo" (PWild (PVar "acc") (PList)) (EApp (EVar "reverseList") (EVar "acc")))
(DFunDef false "mkNamedFrameGo" ((PVar "w") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "assocFind") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "key")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "n")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EVar "acc")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "mkOneLocal") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "recordLocal" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordLocal" ((PAs "w" (PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild)) (PVar "key") (PVar "name") (PVar "loc")) (EIf (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "True"))))))
(DTypeSig false "mkOneLocal" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkOneLocal" ((PAs "w" (PCon "W" (PVar "ctx") (PVar "mid") PWild PWild PWild PWild)) (PVar "name") (PVar "loc")) (EBlock (DoLet false false (PVar "fid") (EApp (EVar "nextFresh") (EVar "ctx"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString "local"))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fid")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "loc"))) (DoExpr (ETuple (EVar "name") (EVar "key")))))
(DTypeSig false "ctxOf" (TyFun (TyCon "W") (TyCon "Ctx")))
(DFunDef false "ctxOf" ((PCon "W" (PVar "ctx") PWild PWild PWild PWild PWild)) (EVar "ctx"))
(DTypeSig false "uriOf" (TyFun (TyCon "W") (TyCon "String")))
(DFunDef false "uriOf" ((PCon "W" PWild PWild (PVar "uri") PWild PWild PWild)) (EVar "uri"))
(DTypeSig false "locWithUriOf" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "locWithUriOf" ((PVar "w") (PVar "l")) (EApp (EApp (EVar "withUri") (EApp (EVar "uriOf") (EVar "w"))) (EVar "l")))
(DTypeSig false "ppNameLoc" (TyFun (TyCon "PropParam") (TyTuple (TyCon "String") (TyCon "Loc"))))
(DFunDef false "ppNameLoc" ((PCon "PropParam" (PVar "n") (PVar "l") PWild PWild)) (ETuple (EVar "n") (EVar "l")))
(DTypeSig false "ifName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DData Private "DefEntry" () ((variant "DefEntry" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Loc") (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig false "collectDefs" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))
(DFunDef false "collectDefs" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EVar "uri")) (EVar "p"))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defsOfDecl") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoLet false false (PVar "site") (ERecordCreate "Declared" ((fa "dcKey" (ELit (LString ""))) (fa "dcNs" (EVar "nsVal")) (fa "dcName" (ELit (LString ""))) (fa "dcModule" (EVar "mid")) (fa "dcOwner" (EApp (EVar "declOwner") (EVar "d"))) (fa "dcUri" (EVar "uri")) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "True")) (fa "dcPublic" (EVar "False")) (fa "dcForm" (EVar "FormSignature")) (fa "dcFirst" (EApp (EVar "declPosLine") (EVar "p"))) (fa "dcLast" (EApp (EVar "declPosEndLine") (EVar "p")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "declareSignature") (EVar "ctx")) (EVar "expSet")) (EVar "site")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "declareEntry") (EVar "ctx")) (EVar "site")) (EApp (EVar "isInterface") (EVar "d")))) (EVar "entries"))) (DoExpr (EBinOp "++" (EVar "entries") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "declareSignature" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Declared") (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "declareSignature" ((PVar "ctx") (PVar "expSet") (PVar "site") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" (PVar "pub") (PVar "n") PWild PWild) () (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "site") "dcModule")) (EVar "nsVal")) (EVar "n"))) (fa "dcName" (EVar "n")) (fa "dcPublic" (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bareDecl") (EVar "inner")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig false "declareEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyFun (TyCon "Bool") (TyFun (TyCon "DefEntry") (TyCon "Unit"))))))
(DFunDef false "declareEntry" ((PVar "ctx") (PVar "site") (PVar "iface") (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") (PVar "loc") (PVar "pub") (PVar "exact"))) (EIf (EBinOp "/=" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EVar "key")) (fa "dcNs" (EVar "ns")) (fa "dcName" (EVar "name")) (fa "dcOwner" (EIf (EApp (EVar "isMember") (EVar "ns")) (EFieldAccess (EVar "site") "dcOwner") (EVar "None"))) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "exact")) (fa "dcPublic" (EVar "pub")) (fa "dcForm" (EIf (EBinOp "&&" (EVar "iface") (EBinOp "==" (EVar "ns") (EVar "nsTy"))) (EVar "FormInterface") (EVar "FormPlain")))))) (ELit LUnit)))
(DTypeSig false "declare" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyCon "Unit"))))
(DFunDef false "declare" ((PVar "ctx") (PVar "row")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "declared")) (EBinOp "::" (EVar "row") (EUnOp "!" (EFieldAccess (EVar "ctx") "declared")))))))
(DTypeSig false "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isMember" ((PVar "ns")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ns") (EVar "nsCtor")) (EBinOp "==" (EVar "ns") (EVar "nsField"))) (EBinOp "==" (EVar "ns") (EVar "nsMethod"))))
(DTypeSig false "declOwner" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declOwner" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataName" None)) true) () (EApp (EVar "Some") (EVar "dataName"))) (arm (PRec "DNewtype" ((rf "newtypeName" None)) true) () (EApp (EVar "Some") (EVar "newtypeName"))) (arm (PRec "DInterface" ((rf "name" None) (rf "methods" PWild)) true) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "valuePub" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "valuePub" (PWild PWild (PCon "True") PWild) (EVar "True"))
(DFunDef false "valuePub" ((PVar "ctx") (PVar "expSet") (PCon "False") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "expSet")) (EVar "n"))))
(DTypeSig false "collectExportedValues" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "collectExportedValues" ((PVar "ctx") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "collectExpValGo") (EVar "ctx")) (EVar "s")) (EVar "decls"))) (DoExpr (EVar "s"))))
(DTypeSig false "collectPreludeValues" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "collectPreludeValues" ((PVar "ctx") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "collectExportedValues") (EVar "ctx")) (EVar "decls"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EApp (EApp (EVar "each") (EApp (EApp (EVar "noteExtern") (EVar "ctx")) (EVar "s"))) (EVar "decls")) (ELit LUnit))) (DoExpr (EVar "s"))))
(DTypeSig false "noteExtern" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteExtern" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" None)) true)) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "edName")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "collectExpValGo" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "collectExpValGo" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DTypeSig" (PCon "True") (PVar "n") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DFunDef" (PCon "True") (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PCon "True")) (rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DLetGroup" (PCon "True") (PVar "binds")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "collectLetNames") (EVar "ctx")) (EVar "s")) (EVar "binds"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "inner") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "collectLetNames" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit")))))
(DFunDef false "collectLetNames" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "nameLocOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyCon "Loc"))))
(DFunDef false "nameLocOf" ((PVar "uri") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))) (arm (PCon "None") () (EApp (EVar "dummyLoc") (EVar "uri")))))
(DTypeSig false "defsOfDecl" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "defsOfDecl" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "arg40") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DTypeSig" PWild PWild PWild PWild)) (EListLit)) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letGroupDef") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub"))) (EVar "binds"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EApp (EVar "dataIsPub") (EVar "vis"))) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "variants"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EApp (EVar "ctorsPub") (EVar "vis"))) (EVar "variants")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p"))))))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EListLit (EVar "con"))))) (DoLet false false (PVar "site") (EApp (EVar "childSite") (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))) (DoExpr (EListLit (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "False")) (EVar "nsCtor")) (EVar "con")) (EVar "site")))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsEffect")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsEffect")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoLet false false (PVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsIface")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "InterfaceMethods") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "ifName") (EVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m")))))) (EVar "methods"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EBinOp "::" (EVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "methods")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))))))) (clause ((PRec "DImpl" () true)) (EListLit)) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "arg40"))))
(DTypeSig false "letGroupDef" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "LetBind") (TyCon "DefEntry")))))))))
(DFunDef false "letGroupDef" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "fallback") (PVar "pub") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "loc")) (EApp (EApp (EVar "letBindSite") (EVar "fallback")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc"))) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))))
(DTypeSig false "variantDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "variantDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "variants") (PVar "locs0")) (ELetGroup ((lgb "def" (clause ((PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ns")) (EVar "name")) (EVar "site")))) (lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "True"))) (PVar "rest")) (PVar "locs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "fields"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EVar "None")) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "False"))) (PVar "rest")) (PVar "locs")) (EBlock (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EListLit)) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConPos" PWild)) (PVar "rest")) (PVar "locs")) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))) (lgb "zipFields" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "None")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EListLit)))) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "l")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EVar "ls")))))) (EApp (EApp (EVar "go") (EVar "variants")) (EVar "locs0"))))
(DTypeSig false "childSite" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "childSite" ((PCons (PVar "l") PWild)) (EVar "l"))
(DFunDef false "childSite" ((PList)) (EVar "None"))
(DTypeSig false "memberDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "DefEntry"))))))))))
(DFunDef false "memberDef" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "ns")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "site"))) (EVar "pub")) (EApp (EVar "isSome") (EVar "site")))))
(DTypeSig false "methodDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "methodDefs" (PWild PWild PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EListLit))))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "c") (PVar "cs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EVar "cs"))))
(DTypeSig false "emitDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "DefEntry") (TyCon "DefEntry")))))
(DFunDef false "emitDef" ((PVar "ctx") (PVar "uri") (PAs "d" (PCon "DefEntry" PWild PWild (PVar "key") (PVar "loc") PWild (PVar "exact")))) (EBlock (DoExpr (EIf (EVar "exact") (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))) (DoExpr (EVar "d"))))
(DTypeSig false "dataIsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataIsPub" ((PCon "VisPrivate")) (EVar "False"))
(DFunDef false "dataIsPub" (PWild) (EVar "True"))
(DTypeSig false "ctorsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "ctorsPub" ((PCon "VisPublic")) (EVar "True"))
(DFunDef false "ctorsPub" (PWild) (EVar "False"))
(DTypeSig false "walkDecls" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkDecls" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkDecls" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "rest")))))
(DTypeSig false "openSpan" (TyFun (TyCon "W") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))
(DFunDef false "openSpan" ((PVar "w") (PVar "p")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoLet false false (PVar "lines") (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "spans")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "lines")))))
(DTypeSig false "recordAlias" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "recordAlias" ((PVar "w") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None) (rf "tyAliasRhs" None)) true) () (EMatch (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "tyAliasRhs")) (arm (PCon "Some" (PVar "key")) () (EBlock (DoLet false false (PCon "W" (PVar "ctx") (PVar "mid") PWild PWild PWild PWild) (EVar "w")) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "aliases")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "tyAliasName"))) (EVar "key"))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig false "walkSurface" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkSurface" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkSurface" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "rest")))))
(DTypeSig false "recordSigName" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordSigName" ((PVar "w") (PVar "decl0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EBlock (DoLet false false (PCon "W" (PVar "ctx") (PVar "mid") (PVar "uri") PWild PWild PWild) (EVar "w")) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "uri")) (EVar "loc"))))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "childLocsOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "childLocsOf" ((PVar "uri") (PVar "p")) (EApp (EApp (EVar "map") (EApp (EVar "mapChildLoc") (EVar "uri"))) (EApp (EVar "declPosChildLocs") (EVar "p"))))
(DTypeSig false "mapChildLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "mapChildLoc" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "mapChildLoc" ((PVar "uri") (PCon "Some" (PVar "l"))) (EApp (EVar "Some") (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))))
(DTypeSig false "recordImplHeads" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))))
(DFunDef false "recordImplHeads" ((PVar "w") (PVar "x0") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "childLocsOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "implHeadsGo") (EVar "w")) (EApp (EApp (EVar "ifaceModId") (EVar "w")) (EVar "iface"))) (EVar "loc")) (EVar "methods")) (EVar "locs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "False")) (EVar "iface")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EApp (EApp (EVar "map") (EApp (EVar "locWithUriOf") (EVar "w"))) (EApp (EVar "implIfaceLoc") (EVar "implSource"))))) (EApp (EApp (EVar "filterMap") (EApp (EVar "headTypeKey") (EVar "w"))) (EVar "tys"))) (EApp (EApp (EVar "methodHeads") (EVar "methods")) (EVar "locs")))))) (clause (PWild) (ELit LUnit))) (lgb "methodHeads" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PList)) (EBinOp "::" (ETuple (EVar "n") (EVar "loc")) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EListLit)))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "l"))) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EVar "ls")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "pushInstance" (TyFun (TyCon "W") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "Unit"))))))))
(DFunDef false "pushInstance" ((PVar "w") (PVar "derived") (PVar "iface") (PVar "loc") (PVar "types") (PVar "methods")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EVar "ctx") "span"))) (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "impls")) (EBinOp "::" (ERecordCreate "ImplSite" ((fa "isIface" (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (fa "isTypes" (EVar "types")) (fa "isUri" (EApp (EVar "uriOf") (EVar "w"))) (fa "isLoc" (EVar "loc")) (fa "isMethods" (EVar "methods")) (fa "isDerived" (EVar "derived")) (fa "isFirst" (EVar "first")) (fa "isLast" (EVar "last")))) (EUnOp "!" (EFieldAccess (EVar "ctx") "impls")))))))
(DTypeSig false "headTypeKey" (TyFun (TyCon "W") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "headTypeKey" ((PVar "w") (PRec "TyCon" ((rf "tyConName" (PVar "name"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyApp" (PVar "f") PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "f")))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "t")))
(DFunDef false "headTypeKey" (PWild PWild) (EVar "None"))
(DTypeSig false "recordInstances" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "recordInstances" ((PVar "w") (PVar "loc") (PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None)) true) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordImplIfaceUse") (EVar "w")) (EVar "iface")) (EApp (EVar "implIfaceLoc") (EVar "implSource")))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys"))))) (arm (PRec "DData" ((rf "dataName" None) (rf "dataDerives" None)) true) () (EApp (EApp (EVar "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "dataName"))) (EVar "dataDerives"))) (arm (PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeDerives" None)) true) () (EApp (EApp (EVar "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "newtypeName"))) (EVar "newtypeDerives"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "recordDerive" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "DeriveRef") (TyCon "Unit")))))
(DFunDef false "recordDerive" ((PVar "w") PWild (PCon "DeriveRef" (PVar "iface") (PCon "None"))) (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EVar "iface")))
(DFunDef false "recordDerive" ((PVar "w") (PVar "tyName") (PCon "DeriveRef" (PVar "iface") (PCon "Some" (PVar "l")))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "True")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "tyName")))) (EListLit)))))
(DTypeSig false "implHeadsGo" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit")))))))
(DFunDef false "implHeadsGo" ((PVar "w") (PVar "ifaceMid") (PVar "loc") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PList)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EListLit))))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PCons (PVar "c") (PVar "cs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "c")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "cs"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "recordImplIfaceUse" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "recordImplIfaceUse" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "recordImplIfaceUse" ((PVar "w") (PVar "iface") (PCon "Some" (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EApp (EVar "uriOf") (EVar "w"))) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))))
(DTypeSig false "ifaceTyKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceTyKey" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") (PCons PWild (PCons (PVar "name") PWild))) () (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (arm PWild () (EVar "k"))))
(DTypeSig false "childLocOr" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Loc"))))
(DFunDef false "childLocOr" ((PVar "fb") (PCon "None")) (EVar "fb"))
(DFunDef false "childLocOr" (PWild (PCon "Some" (PVar "l"))) (EVar "l"))
(DTypeSig false "recordImplHead" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImplHead" ((PVar "w") (PVar "ifaceMid") (PVar "n") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "recordDef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EApp (EApp (EVar "mkKey") (EVar "ifaceMid")) (EVar "nsMethod")) (EVar "n"))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc")))
(DTypeSig false "walkDeclBody" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "walkDeclBody" ((PVar "w") (PVar "x0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild (PVar "pats") (PVar "body") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTypeSig" PWild PWild (PVar "ty") PWild)) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty")) (rf "edBinds" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "b")) (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EListLit (ELit (LString "bind")) (EFieldAccess (EVar "b") "ebHost"))))) (EVar "edBinds"))))) (clause ((PAs "d" (PRec "DData" ((rf "dataParams" None) (rf "dataParamKinds" None) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "dataParams")) (EVar "dataParamKinds"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkCtorBinders") (EVar "w"))) (EVar "dataCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkVariants") (EVar "w")) (EVar "loc")) (EVar "variants"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeParams" None) (rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" (PVar "fieldTy"))) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "newtypeParams")) (EVar "newtypeParamKinds"))) (DoExpr (EApp (EApp (EVar "walkCtorBinders") (EVar "w")) (EVar "newtypeCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "fieldTy"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasParams" None) (rf "tyAliasParamKinds" None) (rf "tyAliasRhs" (PVar "rhs"))) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "tyAliasParams")) (EVar "tyAliasParamKinds"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "rhs"))))) (clause ((PCon "DEffect" PWild PWild (PVar "domain") (PVar "axes") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EApp (EVar "toList") (EVar "domain")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "axis") (PVar "kind"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "kind")))))) (EVar "axes"))))) (clause ((PCon "DUse" PWild (PVar "path") (PVar "useLoc"))) (EApp (EApp (EApp (EVar "walkImport") (EVar "w")) (EApp (EApp (EVar "withUri") (EApp (EVar "uriOf") (EVar "w"))) (EVar "useLoc"))) (EVar "path"))) (clause ((PRec "DInterface" ((rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "typarams")) (EVar "typaramKinds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "s") "superHead"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EFieldAccess (EVar "s") "superParams")))))) (EVar "supers"))) (DoExpr (EApp (EApp (EApp (EVar "walkIfaceMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PAs "d" (PRec "DImpl" ((rf "reqs" None) (rf "methods" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkRequire") (EVar "w")) (EVar "loc"))) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EVar "walkImplMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "PropParam" PWild PWild PWild (PVar "ty"))) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty")))) (EVar "params"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "map") (EVar "ppNameLoc")) (EVar "params")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "body"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "binds"))) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EBinOp ">>" (EVar "attributeName") (EApp (EVar "recordInert") (EVar "w")))) (EVar "attrs"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "attributeName" (TyFun (TyCon "Attr") (TyCon "String")))
(DFunDef false "attributeName" ((PCon "AttrDeprecated" PWild)) (ELit (LString "deprecated")))
(DFunDef false "attributeName" ((PCon "AttrInline")) (ELit (LString "inline")))
(DFunDef false "attributeName" ((PCon "AttrMustUse")) (ELit (LString "must_use")))
(DFunDef false "attributeName" ((PCon "AttrNoInline")) (ELit (LString "noinline")))
(DTypeSig false "walkCtorBinders" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Unit"))))
(DFunDef false "walkCtorBinders" ((PVar "w") (PVar "binders")) (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "binders"))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))) (EVar "binders"))))
(DTypeSig false "walkRequire" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Require") (TyCon "Unit")))))
(DFunDef false "walkRequire" ((PVar "w") (PVar "loc") (PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "r") "requireHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EFieldAccess (EVar "r") "requireArgs")))))
(DTypeSig false "walkVariants" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Unit")))))
(DFunDef false "walkVariants" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Variant" PWild (PVar "payload")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPayload") (EVar "w")) (EVar "loc")) (EVar "payload"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkPayload" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "ConPayload") (TyCon "Unit")))))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConPos" (PVar "tys"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys")))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "walkFieldTys") (EVar "w")) (EVar "loc")) (EVar "fields")))
(DTypeSig false "walkFieldTys" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Unit")))))
(DFunDef false "walkFieldTys" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Field" PWild (PVar "ty")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkIfaceMethods" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))
(DFunDef false "walkIfaceMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "IfaceMethod" PWild (PVar "ty") (PVar "mdef") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "walkMethodDefault") (EVar "w")) (EVar "loc")) (EVar "mdef"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkMethodDefault" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyCon "Unit")))))
(DFunDef false "walkMethodDefault" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "walkMethodDefault" ((PVar "w") (PVar "loc") (PCon "Some" (PCon "MethodDefault" (PVar "clauses")))) (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "clauses")))
(DTypeSig false "walkImplMethods" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Unit")))))
(DFunDef false "walkImplMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" PWild (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "addOwnToEnv" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit"))))))
(DFunDef false "addOwnToEnv" ((PVar "ctx") (PVar "useEnv") (PVar "clash") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "useEnv")) (EVar "slot")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "clash")) (EVar "slot")) (EListLit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerOwnExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerReExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls")))))
(DTypeSig false "registerOwnExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit")))))
(DFunDef false "registerOwnExports" ((PVar "ctx") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whenPub") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (EVar "pub"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "whenPub" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "True")) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "False")) (EIf (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (ELit LUnit)))
(DTypeSig false "addPrivate" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addPrivate" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "True")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey")))
(DTypeSig false "originFor" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "originFor" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "ns") (PVar "o")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "slot")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EVar "ctx") "sibs")) (EVar "me")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "True")) (EVar "slot"))) (arm (PCon "ExportedView") () (EVar "None"))))))))
(DTypeSig false "addExport" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addExport" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "False")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsEffect")) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "EffectLabel") (EVar "mid")) (EVar "name")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addTypeOrigin" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "addTypeOrigin" ((PVar "ctx") (PVar "slot") (PVar "originKey")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "originKey")))) (EVar "known"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeOrigin") (EVar "slot")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "addEntry" ((PVar "ctx") (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "flat")) (EVar "slot")) (EApp (EVar "Some") (EVar "slot"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "Origin") (EVar "hidden")) (EVar "slot")) (EVar "originKey"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EApp (EApp (EVar "addTypeOrigin") (EVar "ctx")) (EVar "slot")) (EVar "originKey")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EApp (EApp (EVar "Member") (EVar "hidden")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))))))
(DTypeSig false "registerReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerReExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EMatch (EApp (EVar "reExportPaths") (EVar "decls")) (arm (PList) () (ELit LUnit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "rowsOf") (EApp (EApp (EVar "reExportRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "slotOf") (EApp (EVar "carriedSlot") (EVar "ctx"))) (DoLet false true (PVar "ownSlot") (ELam ((PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild)) (EIf (EVar "pub") (EApp (EVar "Some") (EApp (EVar "slotOf") (ETuple (EVar "ns") (EVar "name") (EVar "key")))) (EVar "None")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "ownSlot")) (EVar "ownDefs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "slotOf") (EVar "row"))) (EVar "own"))))) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "slotOf")) (EBinOp "<<" (EApp (EVar "map") (EVar "slotOf")) (EVar "rowsOf"))) (EVar "rowsOf")) (EVar "paths")))))))))
(DTypeSig false "addExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "addExports" ((PVar "ctx") (PVar "mid") (PVar "rows")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ns") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))) (EVar "rows")))
(DTypeSig false "reExportPaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "reExportPaths" ((PVar "decls")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PCon "True") (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))) (EVar "decls")))
(DTypeSig false "carriedSlot" (TyFun (TyCon "Ctx") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "carriedSlot" ((PVar "ctx") (PTuple (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "ifaceKey") (EApp (EApp (EApp (EVar "mkKey") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name"))) (DoLet false false (PVar "space") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EIf (EBinOp "&&" (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "ifaceKey")))) (EVar "nsIface") (EVar "ns")))) (DoExpr (EApp (EApp (EVar "scopeSlot") (EVar "space")) (EVar "name")))))
(DTypeSig false "reExportRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLastL") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "plainNamespaces"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "reExportRows" ((PVar "ctx") (PVar "mid") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "memberReExports") (EVar "ctx")) (EVar "mid")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseWild" (PVar "srcPath"))) (EBlock (DoLet false false (PVar "srcMod") (EApp (EVar "joinDotL") (EVar "srcPath"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EVar "ctx")) (EVar "srcMod")) (EApp (EApp (EApp (EVar "membersIn") (EVar "ctx")) (EVar "False")) (EVar "srcMod"))) (EListLit)))))
(DFunDef false "reExportRows" (PWild PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "memberReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "memberReExports" ((PVar "ctx") (PVar "mid") (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "True") PWild PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "namespaces")) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EVar "ctx")) (EVar "mid")) (EVar "srcMod")) (EVar "o"))))
(DFunDef false "memberReExports" ((PVar "ctx") PWild (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "False") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "plainNamespaces")))
(DTypeSig false "exportedRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "exportedRows" ((PVar "ctx") (PVar "srcMod") (PVar "o")) (EApp (EVar "filterMap") (ELam ((PVar "ns")) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "ns") (EVar "o") (EVar "key")))) (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o")))))))
(DTypeSig false "namespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "namespaces" () (EBinOp "::" (EVar "nsCtor") (EVar "plainNamespaces")))
(DTypeSig false "plainNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "plainNamespaces" () (EListLit (EVar "nsVal") (EVar "nsTy") (EVar "nsIface") (EVar "nsMethod") (EVar "nsEffect")))
(DTypeSig false "surfaceRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "surfaceRows" ((PVar "ctx") (PVar "mid") (PVar "exported") (PVar "hidden")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild PWild (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EVar "key")) (ELit LUnit)))) (EVar "exported"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild PWild (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EVar "key")) (ELit LUnit)))) (EVar "hidden"))) (DoLet false true (PVar "holds") (ELam ((PVar "m")) (ELam ((PVar "ns")) (ELam ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "keys")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "ns")) (EVar "name")))))))) (DoLet false true (PVar "kept") (ELam ((PVar "hidesMethod")) (ELam ((PTuple (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "space")) (EApp (EApp (EApp (EVar "holds") (EVar "mid")) (EVar "space")) (EVar "name")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "key") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EVar "not") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EBinOp "&&" (EVar "hidesMethod") (EApp (EVar "own") (EVar "nsMethod")))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsVal")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EApp (EVar "own") (EVar "nsMethod"))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EBinOp "&&" (EApp (EVar "own") (EVar "nsTy")) (EBinOp "==" (EApp (EVar "own") (EVar "nsIface")) (EApp (EApp (EApp (EVar "holds") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name")))) (EApp (EVar "own") (EVar "ns")))))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filter") (EApp (EVar "kept") (EVar "False"))) (EVar "exported")) (EApp (EApp (EVar "filter") (EApp (EVar "kept") (EVar "True"))) (EVar "hidden"))))))
(DData Private "ImportScope" () ((variant "ImportScope" (ConNamed (field "impCtx" (TyCon "Ctx")) (field "impMe" (TyCon "String")) (field "impEnv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "impAlias" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impClash" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impTrack" (TyCon "Bool"))))) ())
(DTypeSig false "processImports" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "processImports" ((PVar "sc") (PVar "decls") (PVar "examples")) (EBlock (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "importRowKey")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importRows") (EVar "sc"))) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EVar "unboundRows") (EVar "sc")) (EApp (EApp (EVar "flatMap") (EApp (EVar "importLabelRows") (EVar "sc"))) (EVar "decls"))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EApp (EApp (EVar "qualifierAliases") (EBinOp "++" (EVar "decls") (EVar "examples"))) (EVar "decls"))))))
(DTypeSig false "bindImportRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "bindImportRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EVar "forEachUnit") (EVar "rows")) (ELam ((PTuple (PVar "ns") (PVar "l") (PVar "originKey"))) (EApp (EApp (EApp (EApp (EVar "bindImported") (EVar "sc")) (EVar "ns")) (EVar "l")) (EVar "originKey")))))
(DTypeSig false "importLabelRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importLabelRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) ((GBool (EBinOp "/=" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "key"))) (ETuple (EVar "nsEffect") (EVar "name") (EVar "key")))) (EApp (EApp (EVar "labelsIn") (EFieldAccess (EVar "sc") "impCtx")) (EApp (EVar "useModId") (EVar "path"))))) (arm PWild () (EListLit))))
(DTypeSig false "unboundRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "unboundRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EApp (EVar "importRowKey") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "importRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "importRowKey" ((PTuple (PVar "ns") (PVar "l") PWild)) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l")))
(DTypeSig false "importAliases" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "importAliases" (PWild (PList)) (ELit LUnit))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "srcPath") (PVar "alias")) PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")) (EBinOp "::" (EApp (EVar "joinDotL") (EVar "srcPath")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "importAliases" ((PVar "sc") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))
(DTypeSig false "importRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "importPathRows") (EVar "sc")) (EVar "path"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "importPathRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLastL") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "nm"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "importMemberRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseWild" (PVar "srcPath"))) (EApp (EApp (EVar "importWildRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath"))))
(DFunDef false "importPathRows" (PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "importMemberRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "importMemberRows" ((PVar "sc") (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "o") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PTuple (PVar "own") (PVar "ctors")) (EMatch (EVar "m") (arm (PCon "UseMember" PWild (PCon "True") PWild PWild) () (ETuple (EApp (EApp (EApp (EApp (EVar "importOneRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "o")))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EListLit))))) (DoExpr (EBinOp "++" (EVar "own") (EVar "ctors")))))
(DTypeSig false "typeCtorRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "typeCtorRows" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "o")) (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "typesIn") (EVar "ctx")) (EVar "slot"))) (DoLet false false (PVar "named") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "slot")))) (EVar "types")) (EListLit (EVar "slot")) (EVar "types"))) (DoLet false false (PVar "homes") (EApp (EApp (EVar "map") (EVar "keyModId")) (EVar "named"))) (DoLet false true (PVar "rowOf") (ELam ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsCtor")) (EVar "c"))) (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "elem") (EApp (EVar "keyModId") (EVar "key"))) (EVar "homes")) (EApp (EVar "Some") (ETuple (EVar "nsCtor") (EVar "c") (EVar "key"))) (EVar "None")))))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "rowOf")) (EApp (EApp (EVar "flatMap") (EApp (EVar "ctorsIn") (EVar "ctx"))) (EVar "named"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "forEachUnit" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forEachUnit" ((PList) PWild) (ELit LUnit))
(DFunDef false "forEachUnit" ((PCons (PVar "x") (PVar "xs")) (PVar "f")) (EBlock (DoExpr (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "forEachUnit") (EVar "xs")) (EVar "f")))))
(DTypeSig false "importOneRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importOneRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "namespaces")))
(DTypeSig false "importPlainRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importPlainRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "plainNamespaces")))
(DTypeSig false "importNsRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))))
(DFunDef false "importNsRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l") (PVar "ns")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "ns")) (EVar "o")) (arm (PCon "Some" (PVar "originKey")) () (EListLit (ETuple (EVar "ns") (EVar "l") (EVar "originKey")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "bindImported" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "bindImported" ((PVar "sc") (PVar "ns") (PVar "l") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (arm (PCon "Some" (PVar "prior")) ((GBool (EBinOp "/=" (EVar "prior") (EVar "originKey")))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")) (EBinOp "::" (EVar "prior") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (EVar "originKey"))) (DoExpr (EIf (EFieldAccess (EVar "sc") "impTrack") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "ns")) (EVar "l")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "trackMethods") (EVar "sc")) (EVar "originKey")) (ELit LUnit)))) (ELit LUnit)))))
(DTypeSig false "trackMethods" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "trackMethods" ((PVar "sc") (PVar "ifaceKey")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "nsMethod")) (EVar "name")) (EVar "key")))) (EApp (EApp (EVar "methodsIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "ifaceKey"))))
(DTypeSig false "importWildRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importWildRows" ((PVar "sc") (PVar "srcMod")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "False")) (EVar "srcMod"))) (DoLet false false (PVar "private") (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EVar "sc") "impCtx") "sibs")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "True")) (EVar "srcMod"))) (arm (PCon "ExportedView") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EFieldAccess (EVar "sc") "impCtx")) (EVar "srcMod")) (EVar "exported")) (EVar "private")))))
(DTypeSig false "walkImport" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "UsePath") (TyCon "Unit")))))
(DFunDef false "walkImport" (PWild PWild (POr (PCon "UseName" (PList)) (PCon "UseName" (PList PWild)))) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") (PVar "loc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLastL") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EApp (EApp (EVar "endToken") (EVar "nm")) (EVar "loc")))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EVar "each") (EApp (EApp (EVar "recordImportMember") (EVar "w")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "walkImport" (PWild PWild (PCon "UseWild" PWild)) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseAlias" PWild (PVar "alias"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "alias")))
(DTypeSig false "recordImportMember" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "Unit")))))
(DFunDef false "recordImportMember" ((PAs "w" (PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild)) (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PVar "alias") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "withUri") (EVar "uri")) (EApp (EVar "useMemberLoc") (EVar "m")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EVar "srcMod")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "/=" (EVar "alias") (EVar "name")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EVar "endToken") (EVar "alias")) (EVar "written"))) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")) (EBinOp "::" (EVar "alias") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")))))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "recordImported" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImported" ((PVar "w") (PVar "srcMod") (PVar "name") (PVar "site")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoLet false false (PVar "key") (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "name"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "site")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "imports")) (EVar "key")) (ETuple (EApp (EVar "uriOf") (EVar "w")) (EVar "site"))))))
(DTypeSig false "memberKey" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "memberKey" ((PCon "W" (PVar "ctx") (PVar "me") PWild PWild PWild PWild) (PVar "srcMod") (PVar "name")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "ns")) (EVar "name")))) (EVar "importMemberNamespaces")))
(DTypeSig false "importMemberNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "importMemberNamespaces" () (EListLit (EVar "nsTy") (EVar "nsVal") (EVar "nsMethod") (EVar "nsCtor") (EVar "nsEffect")))
(DTypeSig false "preludeParseRuntime" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseRuntime" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseCore" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseCore" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseMemo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "preludeParseMemo" ((PVar "mid") (PVar "src")) (EBlock (DoLet false false (PVar "slot") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EVar "preludeParseRuntime") (EVar "preludeParseCore"))) (DoExpr (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "r"))) ((GBool (EBinOp "==" (EVar "k") (EVar "src")))) (EVar "r")) (arm PWild () (EBlock (DoLet false false (PVar "r") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "r"))))) (DoExpr (EVar "r"))))))))
(DTypeSig false "seedPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "seedPrelude" ((PVar "ctx") (PVar "mid") (PVar "src")) (EMatch (EApp (EApp (EVar "preludeParseMemo") (EVar "mid")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "expSet")) (EVar "mid")) (EVar "decls")))) (DoExpr (EApp (EVar "fillPrelude") (EVar "ctx")))))))
(DTypeSig false "preludeDefEntries" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefEntries" ((PVar "expSet") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "preludeDefsOfDecl") (EVar "expSet")) (EVar "mid")) (EVar "d")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "preludeDefsOfDecl" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefsOfDecl" ((PVar "expSet") (PVar "mid") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EApp (EVar "consIf") (EApp (EVar "dataIsPub") (EVar "vis"))) (ETuple (EVar "nsTy") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "preludeVariant") (EVar "mid"))) (EVar "variants")))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EListLit (ETuple (EVar "nsTy") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (ETuple (EVar "nsCtor") (EVar "con") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "con"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (ETuple (EVar "nsTy") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EIf (EVar "pub") (EListLit (ETuple (EVar "nsEffect") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsEffect")) (EVar "n")))) (EListLit))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (ETuple (EVar "nsTy") (EVar "name") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name")))) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (ETuple (EVar "nsIface") (EVar "name") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name")))) (EApp (EApp (EVar "map") (EApp (EVar "preludeMethod") (EVar "mid"))) (EVar "methods"))))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "valEntry" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "valEntry" ((PVar "expSet") (PVar "mid") (PVar "pub") (PVar "n")) (EIf (EBinOp "||" (EVar "pub") (EApp (EApp (EVar "memberOfRaw") (EVar "expSet")) (EVar "n"))) (EListLit (ETuple (EVar "nsVal") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n")))) (EListLit)))
(DTypeSig false "memberOfRaw" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "memberOfRaw" ((PVar "s") (PVar "k")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "s"))))
(DTypeSig false "preludeVariant" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "preludeVariant" ((PVar "mid") (PCon "Variant" (PVar "cn") PWild)) (EListLit (ETuple (EVar "nsCtor") (EVar "cn") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn")))))
(DTypeSig false "preludeMethod" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeMethod" ((PVar "mid") (PVar "m")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "ifName") (EVar "m"))) (DoExpr (ETuple (EVar "nsMethod") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsMethod")) (EVar "n"))))))
(DTypeSig false "consIf" (TyFun (TyCon "Bool") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "consIf" ((PCon "False") PWild (PVar "xs")) (EVar "xs"))
(DFunDef false "consIf" ((PCon "True") (PVar "x") (PVar "xs")) (EBinOp "::" (EVar "x") (EVar "xs")))
(DTypeSig false "fillPrelude" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "fillPrelude" ((PVar "ctx")) (EApp (EApp (EVar "each") (EApp (EVar "bindPrelude") (EVar "ctx"))) (EVar "preludeModules")))
(DTypeSig false "bindPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "bindPrelude" ((PVar "ctx") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modExp")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EVar "rows")))))
(DTypeSig false "bindRows" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "bindRows" ((PVar "ctx") (PVar "rows")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ns") (PVar "l") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "prelude")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l"))) (EVar "key")))) (EVar "rows")))
(DTypeSig false "indexModule" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "indexModule" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "src")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")))))
(DTypeSig false "indexParsed" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyCon "Unit")))))))
(DFunDef false "indexParsed" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "Whole")) (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")) (EListLit)))
(DData Private "Depth" () ((variant "Whole" (ConPos)) (variant "Surface" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Depth")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Surface") (PCon "Surface")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "indexAs" (TyFun (TyCon "Depth") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit")))))))))
(DFunDef false "indexAs" ((PVar "depth") (PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions") (PVar "examples")) (EBlock (DoLet false false (PVar "paired") (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "ownDefs") (EApp (EApp (EApp (EApp (EApp (EVar "collectDefs") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "paired"))) (DoLet false false (PVar "useEnv") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "aliasM") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "clash") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "sc") (ERecordCreate "ImportScope" ((fa "impCtx" (EVar "ctx")) (fa "impMe" (EVar "mid")) (fa "impEnv" (EVar "useEnv")) (fa "impAlias" (EVar "aliasM")) (fa "impClash" (EVar "clash")) (fa "impTrack" (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")))))) (DoExpr (EApp (EApp (EApp (EVar "processImports") (EVar "sc")) (EVar "decls")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "examples")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addOwnToEnv") (EVar "ctx")) (EVar "useEnv")) (EVar "clash")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modules")) (EVar "mid")) (EApp (EVar "useModuleIds") (EVar "decls")))) (DoLet false false (PVar "w") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "W") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "useEnv")) (EVar "aliasM")) (EVar "clash"))) (DoExpr (EIf (EBinOp "==" (EVar "depth") (EVar "Surface")) (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "paired")) (EBlock (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "paired"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkExample") (EVar "w"))) (EVar "examples"))))))))
(DTypeSig false "walkExample" (TyFun (TyCon "W") (TyFun (TyTuple (TyCon "Decl") (TyCon "DeclPos")) (TyCon "Unit"))))
(DFunDef false "walkExample" ((PVar "w") (PTuple (PVar "d") (PVar "p"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p"))))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EApp (EApp (EVar "nameLocOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))))))
(DTypeSig true "doctestDecls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos")))))
(DFunDef false "doctestDecls" ((PVar "sources")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "source")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "source")) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (arm (PCon "None") () (EListLit))))) (EVar "sources")))
(DTypeSig false "processModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "processModules" ((PVar "ctx") (PVar "read") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "mid") (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false PWild (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EVar "indexModule") (EVar "ctx")) (EVar "mid")) (EVar "path")) (EVar "src"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "processParsed" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Unit"))))
(DFunDef false "processParsed" (PWild (PList)) (ELit LUnit))
(DFunDef false "processParsed" ((PVar "ctx") (PCons (PTuple (PVar "mid") (PVar "path") (PVar "decls") (PVar "positions")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions"))) (DoExpr (EApp (EApp (EVar "processParsed") (EVar "ctx")) (EVar "rest")))))
(DTypeSig false "getSrc" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "getSrc" ((PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "newCtx" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyCon "Ctx")))
(DFunDef false "newCtx" ((PVar "sibs")) (ERecordCreate "Ctx" ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "originOf" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modExp" (EApp (EVar "hmNew") (ELit LUnit))) (fa "privOrigin" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modPriv" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sibs" (EVar "sibs")) (fa "tyCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tyOrigins" (EApp (EVar "hmNew") (ELit LUnit))) (fa "ifaceMethods" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "prelude" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modLabels" (EApp (EVar "hmNew") (ELit LUnit))) (fa "recordCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "opCnt" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (ELit (LString ""))))))
(DTypeSig false "ownRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Ctx"))))
(DFunDef false "ownRows" ((PVar "ctx") (PVar "mid")) (ERecordUpdate (EVar "ctx") ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (EBinOp "++" (EVar "mid") (EVar "sep"))))))
(DTypeSig false "emptyIndex" (TyFun (TyCon "Unit") (TyCon "RefIndex")))
(DFunDef false "emptyIndex" (PWild) (EApp (EVar "indexOf") (EApp (EVar "newCtx") (EListLit))))
(DTypeSig false "indexOf" (TyFun (TyCon "Ctx") (TyCon "RefIndex")))
(DFunDef false "indexOf" ((PVar "ctx")) (ERecordCreate "RefIndex" ((fa "defs" (EFieldAccess (EVar "ctx") "defs")) (fa "refs" (EFieldAccess (EVar "ctx") "refs")) (fa "occ" (EFieldAccess (EVar "ctx") "occ")) (fa "looseIn" (EFieldAccess (EVar "ctx") "looseIn")) (fa "declared" (EUnOp "!" (EFieldAccess (EVar "ctx") "declared"))) (fa "impls" (EUnOp "!" (EFieldAccess (EVar "ctx") "impls"))) (fa "imports" (EFieldAccess (EVar "ctx") "imports")) (fa "modules" (EFieldAccess (EVar "ctx") "modules")) (fa "aliases" (EFieldAccess (EVar "ctx") "aliases")) (fa "renames" (EFieldAccess (EVar "ctx") "renames")) (fa "spans" (EFieldAccess (EVar "ctx") "spans")) (fa "ops" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt"))))))
(DTypeSig true "buildRefIndex" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndex" ((PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "parseCache") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCached") (EVar "parseCache")) (EVar "read")) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EApp (EVar "emptyIndex") (ELit LUnit))) (arm (PCon "Ok" (PVar "mods")) () (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "processModules") (EVar "ctx")) (EVar "read")) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))))))
(DTypeSig true "buildRefIndexDisk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexDisk" ((PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndex") (EVar "noOverride")) (EVar "entry")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DTypeSig false "noOverride" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "noOverride" (PWild) (EVar "None"))
(DTypeSig false "enumerateMdkFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "enumerateMdkFiles" ((PVar "root")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "enumerateWithin") (ELit (LInt 1000000000))) (ELam (PWild) (EVar "False"))) (EVar "root"))))
(DTypeSig true "enumerateWithin" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "enumerateWithin" ((PVar "limit") (PVar "closed") (PVar "root")) (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "left") (EApp (EVar "Ref") (EVar "limit"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "root"))) (DoExpr (ETuple (EApp (EVar "sort") (EUnOp "!" (EVar "acc"))) (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0)))))))
(DTypeSig false "enumerateDir" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "enumerateDir" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EApp (EVar "enumerateEntries") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EApp (EVar "sort") (EApp (EVar "dropDotEntries") (EVar "entries")))))))
(DTypeSig false "enumerateEntries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateEntries" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "left")) (EBinOp "-" (EUnOp "!" (EVar "left")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "enumerateOne") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EVar "name"))) (DoExpr (EApp (EVar "go") (EVar "rest")))) (ELit LUnit))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "enumerateOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateOne" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EIf (EApp (EVar "not") (EApp (EVar "closed") (EVar "full"))) (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "full")) (ELit LUnit))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (EVar "full") (EUnOp "!" (EVar "acc")))) (ELit LUnit)))))))
(DTypeSig false "dropDotEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropDotEntries" ((PList)) (EListLit))
(DFunDef false "dropDotEntries" ((PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "n")) (EApp (EVar "dropDotEntries") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "n") (EApp (EVar "dropDotEntries") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "midPathsOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "midPathsOf" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EApp (EApp (EApp (EVar "canonicalPathId") (EListLit)) (EListLit (EVar "root"))) (EVar "path")) (EVar "path")))) (EApp (EVar "enumerateMdkFiles") (EVar "root"))))
(DTypeSig false "directImportIds" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "directImportIds" ((PList)) (EListLit))
(DFunDef false "directImportIds" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "m") (ELit (LString "core"))) (EApp (EVar "directImportIds") (EVar "rest")) (EBinOp "::" (EVar "m") (EApp (EVar "directImportIds") (EVar "rest")))))))
(DFunDef false "directImportIds" ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "directImportIds") (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "directImportIds" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImportIds") (EVar "rest")))
(DTypeSig false "registerMidPaths" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "registerMidPaths" ((PVar "ctx") (PVar "byMid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "mid") (PVar "path")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (EVar "path"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "midsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "midsOf" ((PList)) (EListLit))
(DFunDef false "midsOf" ((PCons (PTuple (PVar "mid") PWild) (PVar "rest"))) (EBinOp "::" (EVar "mid") (EApp (EVar "midsOf") (EVar "rest"))))
(DTypeSig false "topoVisitAll" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisitAll" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "mid") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisit") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EVar "mid"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "topoVisit" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisit" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "parse") (EVar "path")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EApp (EVar "directImportIds") (EVar "decls")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "decls") (EVar "positions")) (EUnOp "!" (EVar "acc")))))))))))))))))
(DTypeSig false "topoOrderModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))))))
(DFunDef false "topoOrderModules" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EBinOp "++" (EVar "first") (EApp (EVar "midsOf") (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverseList") (EUnOp "!" (EVar "acc"))))))
(DTypeSig true "buildRefIndexProject" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexProject" ((PVar "read") (PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndexOver") (ELam ((PVar "_path") (PVar "src")) (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (EVar "projectRoot")) (EApp (EApp (EVar "projectSources") (EVar "read")) (EVar "projectRoot"))) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DData Abstract "ProjectSource" () ((variant "ProjectSource" (ConNamed (field "psModule" (TyCon "String")) (field "psPath" (TyCon "String")) (field "psText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ProjectSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ProjectSource" ((rf "psModule" (PVar "$der$a0")) (rf "psPath" (PVar "$der$a1")) (rf "psText" (PVar "$der$a2"))) false) (PRec "ProjectSource" ((rf "psModule" (PVar "$der$b0")) (rf "psPath" (PVar "$der$b1")) (rf "psText" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DTypeSig true "projectSources" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ProjectSource"))))))
(DFunDef false "projectSources" ((PVar "read") (PVar "projectRoot")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ERecordCreate "ProjectSource" ((fa "psModule" (EVar "mid")) (fa "psPath" (EVar "path")) (fa "psText" (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path"))))))) (EApp (EVar "midPathsOf") (EVar "projectRoot"))))
(DTypeSig true "buildRefIndexOver" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ProjectSource")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndexOver" ((PVar "parse") (PVar "projectRoot") (PVar "sources") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "midPaths") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "psModule") (EFieldAccess (EVar "s") "psPath")))) (EVar "sources"))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "source")) (EMatch (EFieldAccess (EVar "source") "psText") (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "source") "psPath")) (EVar "text")) (EVar "texts"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "sources"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")))) (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EListLit (EVar "projectRoot"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ETuple (EVar "mid") (EVar "path") (EListLit)))) (EVar "midPaths"))))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EVar "topoOrderModules") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EListLit)) (EVar "midPaths"))) (DoExpr (EApp (EApp (EVar "processParsed") (EVar "ctx")) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))
(DData Public "SymbolSources" () ((variant "SymbolSources" (ConNamed (field "siRead" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "siParse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))) (field "siExamples" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))))) (field "siWalked" (TyFun (TyCon "Bool") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Unit"))))) (field "siRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "siProject" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siLibrary" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siHeld" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Held"))))) (field "siKeep" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Unit")))) (field "siReused" (TyFun (TyCon "String") (TyCon "Unit")))))) ())
(DData Public "Indexed" () ((variant "Indexed" (ConNamed (field "ixImports" (TyApp (TyCon "List") (TyCon "String"))) (field "ixScope" (TyApp (TyCon "List") (TyCon "ScopeWrite"))) (field "ixReads" (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))))) ())
(DTypeSig false "distinctReads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))) (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer")))))
(DFunDef false "distinctReads" ((PVar "reads")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "read") (PVar "answer"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "questionId") (EVar "read"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EVar "kept")))))) (ELit LUnit)))))) (EVar "reads"))) (DoExpr (EUnOp "!" (EVar "kept")))))
(DTypeSig false "questionId" (TyFun (TyCon "ScopeRead") (TyCon "String")))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "False") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "True") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "h")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "False") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "True") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadLabels" (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "l")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadTypes" (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "t")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadCtors" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMethods" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadRecord" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "r")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "hdText" (TyCon "String")) (field "hdKey" (TyCon "String")) (field "hdIndexed" (TyCon "Indexed"))))) ())
(DData Private "Plan" () ((variant "Plan" (ConNamed (field "plSources" (TyCon "SymbolSources")) (field "plTexts" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "plParses" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))) ())
(DTypeSig false "textDigest" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "textDigest" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plTexts")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EMatch (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "hashStringHex") (EVar "src"))) (arm (PCon "None") () (ELit (LString "?"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "digest")) (EFieldAccess (EVar "plan") "plTexts"))) (DoExpr (EVar "digest"))))))
(DTypeSig false "parseOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "parseOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plParses")) (arm (PCon "Some" (PVar "parsed")) () (EVar "parsed")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path"))) (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siParse") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "parsed")) (EFieldAccess (EVar "plan") "plParses"))) (DoExpr (EVar "parsed"))))))
(DTypeSig false "importsOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importsOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "==" (EFieldAccess (EVar "held") "hdText") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))))) (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixImports"))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "directImportIds") (EVar "decls")))) (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path"))))))
(DTypeSig false "orderModules" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "orderModules" ((PVar "ctx") (PVar "plan") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EBinOp "++" (EVar "first") (EApp (EVar "midsOf") (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverseList") (EUnOp "!" (EVar "acc"))))))
(DTypeSig false "orderVisit" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "orderVisit" ((PVar "ctx") (PVar "plan") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "importsOf") (EVar "plan")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "imports")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EVar "imports"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "imports")) (EUnOp "!" (EVar "acc")))))))))))))))
(DTypeSig true "buildSymbolIndex" (TyFun (TyCon "SymbolSources") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildSymbolIndex" ((PVar "srcs")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EFieldAccess (EVar "srcs") "siRoots")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ETuple (EVar "mid") (EVar "path") (EListLit)))) (EFieldAccess (EVar "srcs") "siProject"))))) (DoLet false false (PVar "library") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "library")) (EVar "mid")) (ELit LUnit)))) (EFieldAccess (EVar "srcs") "siLibrary"))) (DoLet false false (PVar "plan") (ERecordCreate "Plan" ((fa "plSources" (EVar "srcs")) (fa "plTexts" (EApp (EVar "hmNew") (ELit LUnit))) (fa "plParses" (EApp (EVar "hmNew") (ELit LUnit)))))) (DoLet false false (PVar "roles") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "pair")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSubject")) (ELit (LString "subject")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSibling")) (EBinOp "++" (EBinOp "++" (ELit (LString "sibling of ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pair") "spSubject"))) (ELit (LString "")))))))) (EFieldAccess (EVar "ctx") "sibs"))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EVar "orderModules") (EVar "ctx")) (EVar "plan")) (EListLit (ELit (LString "runtime")) (ELit (LString "core")))) (EBinOp "++" (EFieldAccess (EVar "srcs") "siLibrary") (EFieldAccess (EVar "srcs") "siProject")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "seedScope") (EVar "ctx")) (EVar "plan")) (EVar "mods"))) (EVar "preludeModules"))) (DoLet false false (PVar "prelude") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "preludeDigest") (EVar "plan")) (EVar "mods"))) (EVar "preludeModules")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "indexFile") (EVar "ctx")) (EVar "plan")) (EVar "library")) (EVar "roles")) (EVar "prelude"))) (EVar "mods")))))
(DTypeSig false "preludeModules" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "preludeModules" () (EListLit (ELit (LString "core")) (ELit (LString "runtime"))))
(DTypeSig false "pathOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOf" ((PVar "mods") (PVar "wanted")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EVar "path"))) (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "mid") PWild PWild)) (EBinOp "==" (EVar "mid") (EVar "wanted")))) (EVar "mods"))))
(DTypeSig false "preludeDigest" (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "preludeDigest" ((PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (arm (PCon "None") () (ELit (LString "-")))))
(DTypeSig false "seedScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "seedScope" ((PVar "ctx") (PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted"))) (EApp (EVar "parseOf") (EVar "plan"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "inScope") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "wanted")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "noteValue") (EVar "ctx")) (EVar "inScope"))) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "inScope")) (EVar "wanted")) (EVar "decls"))))))))
(DTypeSig false "noteValue" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteValue" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "name")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "indexFile" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "indexFile" ((PVar "ctx") (PVar "plan") (PVar "library") (PVar "roles") (PVar "prelude") (PTuple (PVar "mid") (PVar "path") (PVar "imports"))) (EBlock (DoLet false false (PVar "srcs") (EFieldAccess (EVar "plan") "plSources")) (DoLet false false (PVar "text") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (DoLet false false (PVar "depth") (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "library")) (EVar "mid"))) (EVar "Surface") (EVar "Whole"))) (DoLet false false (PVar "shape") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (ELit (LString "whole")) (ELit (LString "surface")))) (DoLet false false (PVar "role") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "roles")) (EVar "mid")))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "prelude"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString "")))) (DoLet false false (PVar "isPrelude") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EVar "preludeModules"))) (DoLet false true (PVar "fresh") (ELam ((PTuple (PVar "decls") (PVar "positions"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "ownRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "examples") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (EApp (EFieldAccess (EVar "srcs") "siExamples") (EVar "path")) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "depth")) (EVar "own")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions")) (EVar "examples"))) (DoExpr (EIf (EVar "isPrelude") (EApp (EVar "fillPrelude") (EVar "ctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EFieldAccess (EVar "srcs") "siWalked") (EBinOp "==" (EVar "depth") (EVar "Whole"))) (EApp (EVar "indexOf") (EVar "own"))) (EVar "path"))) (DoLet false false (PVar "made") (ERecordCreate "Indexed" ((fa "ixImports" (EVar "imports")) (fa "ixScope" (EApp (EVar "reverseList") (EUnOp "!" (EFieldAccess (EVar "own") "scopeLog")))) (fa "ixReads" (EApp (EVar "distinctReads") (EUnOp "!" (EFieldAccess (EVar "own") "scopeReads"))))))) (DoExpr (EApp (EApp (EFieldAccess (EVar "srcs") "siKeep") (EVar "path")) (ERecordCreate "Held" ((fa "hdText" (EVar "text")) (fa "hdKey" (EVar "key")) (fa "hdIndexed" (EVar "made"))))))))) (DoLet false true (PVar "answered") (ELam ((PTuple (PVar "read") (PVar "was"))) (EBinOp "==" (EApp (EApp (EVar "answerNow") (EVar "ctx")) (EVar "read")) (EVar "was")))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "srcs") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "held") "hdKey") (EVar "key")) (EApp (EVar "not") (EVar "isPrelude"))) (EApp (EApp (EVar "all") (EVar "answered")) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixReads"))))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "applyScope") (EVar "ctx"))) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixScope"))) (DoExpr (EApp (EFieldAccess (EVar "srcs") "siReused") (EVar "path"))))) (arm PWild () (EApp (EApp (EVar "each") (EVar "fresh")) (EApp (EVar "toList") (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path")))))))))
(DTypeSig true "buildRefIndexProjectDisk" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))
(DFunDef false "buildRefIndexProjectDisk" ((PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EVar "buildRefIndexProject") (EVar "noOverride")) (EVar "projectRoot")) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DTypeSig true "defsOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "defsOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "defs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverseList") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "usesOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "usesOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "refs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverseList") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "binderAt" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "binderAt" ((PVar "idx") (PVar "uri") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EVar "uri")) (EFieldAccess (EVar "idx") "occ"))) (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "scanOcc") (EVar "line")) (EVar "col")) (EUnOp "!" (EVar "r"))))))
(DTypeSig false "scanOcc" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "scanOcc" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "loc") (PVar "key")) (PVar "rest"))) (EIf (EApp (EApp (EApp (EVar "locContains") (EVar "loc")) (EVar "line")) (EVar "col")) (EApp (EVar "Some") (EVar "key")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "locContains" (TyFun (TyCon "Loc") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "locContains" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (PVar "line") (PVar "col")) (EIf (EBinOp "<" (EVar "line") (EVar "sl")) (EVar "False") (EIf (EBinOp ">" (EVar "line") (EVar "el")) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "sl")) (EBinOp "<" (EVar "col") (EVar "sc"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "el")) (EBinOp ">" (EVar "col") (EVar "ec"))) (EVar "False") (EIf (EVar "otherwise") (EVar "True") (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig true "riOps" (TyFun (TyCon "RefIndex") (TyCon "Int")))
(DFunDef false "riOps" ((PVar "idx")) (EFieldAccess (EVar "idx") "ops"))
(DTypeSig true "allDefKeys" (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allDefKeys" ((PVar "idx")) (EApp (EVar "hmKeys") (EFieldAccess (EVar "idx") "defs")))
(DTypeSig true "usesCount" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "usesCount" ((PVar "idx") (PVar "key")) (EApp (EVar "listLength") (EApp (EApp (EVar "usesOf") (EVar "idx")) (EVar "key"))))
(DTypeSig true "occCountFor" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "occCountFor" ((PVar "idx") (PVar "uri")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "uri")) (EFieldAccess (EVar "idx") "occ")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "listLength") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig false "reverseList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseList" ((PVar "xs")) (EApp (EApp (EVar "reverseGo") (EVar "xs")) (EListLit)))
(DTypeSig false "reverseGo" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseGo" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "reverseGo") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "listLength" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listLength" ((PVar "xs")) (EApp (EApp (EVar "lengthGo") (EVar "xs")) (ELit (LInt 0))))
(DTypeSig false "lengthGo" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lengthGo" ((PList) (PVar "n")) (EVar "n"))
(DFunDef false "lengthGo" ((PCons PWild (PVar "xs")) (PVar "n")) (EApp (EApp (EVar "lengthGo") (EVar "xs")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))
(DTypeSig false "joinDotL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDotL" ((PList)) (ELit (LString "")))
(DFunDef false "joinDotL" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinDotL" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "joinDotL") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "splitLastL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "splitLastL" ((PList)) (EVar "None"))
(DFunDef false "splitLastL" ((PList (PVar "x"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "x"))))
(DFunDef false "splitLastL" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "pre") (PVar "last"))) (ETuple (EBinOp "::" (EVar "x") (EVar "pre")) (EVar "last")))) (EApp (EVar "splitLastL") (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "implIfaceLoc" false) (mem "patAnnotTys" false) (mem "variantName" false) (mem "Loc" true) (mem "Ty" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "GuardArm" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLoc" false) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "SiblingPair" true) (mem "FieldAssign" true) (mem "Constraint" true) (mem "Require" true) (mem "Super" true) (mem "DeriveRef" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "KindAnn" true) (mem "Attr" true) (mem "ExternBind" true) (mem "OpPlace" true) (mem "Section" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "DeclPos" false) (mem "Positions" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "siblingPairsOf" false) (mem "loadProgramFilesLocatedCached" false) (mem "canonicalPathId" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "qualifierAliases" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "carriedRows" false) (mem "explicitOverWild" false) (mem "importPathOf" false) (mem "useModId" false) (mem "useModuleIds" false) (mem "viewFor" false) (mem "isSubjectIn" false) (mem "ExportView" true))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "sort" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys"))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig false "sep" (TyCon "String"))
(DFunDef false "sep" () (ELit (LString "\t")))
(DTypeSig true "nsVal" (TyCon "String"))
(DFunDef false "nsVal" () (ELit (LString "val")))
(DTypeSig true "nsTy" (TyCon "String"))
(DFunDef false "nsTy" () (ELit (LString "ty")))
(DTypeSig true "nsCtor" (TyCon "String"))
(DFunDef false "nsCtor" () (ELit (LString "ctor")))
(DTypeSig true "nsField" (TyCon "String"))
(DFunDef false "nsField" () (ELit (LString "field")))
(DTypeSig true "nsMethod" (TyCon "String"))
(DFunDef false "nsMethod" () (ELit (LString "method")))
(DTypeSig false "nsIface" (TyCon "String"))
(DFunDef false "nsIface" () (ELit (LString "iface")))
(DTypeSig true "nsEffect" (TyCon "String"))
(DFunDef false "nsEffect" () (ELit (LString "effect")))
(DTypeSig true "nsInert" (TyCon "String"))
(DFunDef false "nsInert" () (ELit (LString "inert")))
(DTypeSig false "inertKey" (TyCon "String"))
(DFunDef false "inertKey" () (EApp (EApp (EApp (EVar "mkKey") (ELit (LString ""))) (EVar "nsInert")) (ELit (LString ""))))
(DTypeSig false "scopeSlot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "scopeSlot" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "mkKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "mkKey" ((PVar "modId") (PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "modId") (EVar "sep")) (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "extKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "extKey" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext")) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ns"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DData Public "RefIndex" () ((variant "RefIndex" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "impls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "ops" (TyCon "Int"))))) ())
(DData Public "LooseUse" () ((variant "LooseUse" (ConNamed (field "luKey" (TyCon "String")) (field "luName" (TyCon "String")) (field "luUri" (TyCon "String")) (field "luFirst" (TyCon "Int")) (field "luLast" (TyCon "Int")) (field "luAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "luBinder" (TyCon "Bool"))))) ())
(DData Public "DeclForm" () ((variant "FormSignature" (ConPos)) (variant "FormInterface" (ConPos)) (variant "FormPlain" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DeclForm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FormSignature") (PCon "FormSignature")) () (EVar "True")) (arm (PTuple (PCon "FormInterface") (PCon "FormInterface")) () (EVar "True")) (arm (PTuple (PCon "FormPlain") (PCon "FormPlain")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Declared" () ((variant "Declared" (ConNamed (field "dcKey" (TyCon "String")) (field "dcNs" (TyCon "String")) (field "dcName" (TyCon "String")) (field "dcModule" (TyCon "String")) (field "dcOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcUri" (TyCon "String")) (field "dcLoc" (TyCon "Loc")) (field "dcExact" (TyCon "Bool")) (field "dcPublic" (TyCon "Bool")) (field "dcForm" (TyCon "DeclForm")) (field "dcFirst" (TyCon "Int")) (field "dcLast" (TyCon "Int"))))) ())
(DData Public "ImplSite" () ((variant "ImplSite" (ConNamed (field "isIface" (TyCon "String")) (field "isTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "isUri" (TyCon "String")) (field "isLoc" (TyCon "Loc")) (field "isMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (field "isDerived" (TyCon "Bool")) (field "isFirst" (TyCon "Int")) (field "isLast" (TyCon "Int"))))) ())
(DData Private "Ctx" () ((variant "Ctx" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "originOf" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modExp" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))) (field "privOrigin" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modPriv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))) (field "sibs" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "tyCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "tyOrigins" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "ifaceMethods" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "defSeen" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "prelude" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Declared")))) (field "impls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ImplSite")))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "modLabels" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "recordCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "span" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "opCnt" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "fresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scopeLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ScopeWrite")))) (field "scopeReads" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))) (field "reader" (TyCon "String"))))) ())
(DData Public "ScopeWrite" () ((variant "TypeCtors" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (variant "InterfaceMethods" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "RecordCtor" (ConPos (TyCon "String"))) (variant "EffectLabel" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "TypeOrigin" (ConPos (TyCon "String") (TyCon "String"))) (variant "Origin" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String"))) (variant "Member" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "scope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "scope" ((PVar "ctx") (PVar "write")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeLog")) (EBinOp "::" (EVar "write") (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeLog"))))) (DoExpr (EApp (EApp (EVar "applyScope") (EVar "ctx")) (EVar "write")))))
(DData Public "ScopeRead" () ((variant "ReadOrigin" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadMembers" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadLabels" (ConPos (TyCon "String"))) (variant "ReadTypes" (ConPos (TyCon "String"))) (variant "ReadCtors" (ConPos (TyCon "String"))) (variant "ReadMethods" (ConPos (TyCon "String"))) (variant "ReadRecord" (ConPos (TyCon "String")))) ())
(DData Public "Answer" () ((variant "GotKey" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "GotRows" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))) (variant "GotPairs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "GotNames" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "GotFlag" (ConPos (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "Answer")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GotKey" (PVar "$der$a0")) (PCon "GotKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotRows" (PVar "$der$a0")) (PCon "GotRows" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotPairs" (PVar "$der$a0")) (PCon "GotPairs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotNames" (PVar "$der$a0")) (PCon "GotNames" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotFlag" (PVar "$der$a0")) (PCon "GotFlag" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "answerNow" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyCon "Answer"))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadOrigin" (PVar "hidden") (PVar "slot"))) (EApp (EVar "GotKey") (EApp (EApp (EVar "hmGet") (EVar "slot")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMembers" (PVar "hidden") (PVar "mid"))) (EApp (EVar "GotRows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadLabels" (PVar "mid"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EFieldAccess (EVar "ctx") "modLabels")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadTypes" (PVar "slot"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadCtors" (PVar "key"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "tyCtors")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMethods" (PVar "key"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "ifaceMethods")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadRecord" (PVar "key"))) (EApp (EVar "GotFlag") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "recordCtors")))))
(DTypeSig false "originTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))
(DFunDef false "originTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "privOrigin") (EFieldAccess (EVar "ctx") "originOf")))
(DTypeSig false "memberTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "memberTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "modPriv") (EFieldAccess (EVar "ctx") "modExp")))
(DTypeSig false "noteRead" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyFun (TyCon "Answer") (TyCon "Unit")))))
(DFunDef false "noteRead" ((PVar "ctx") (PVar "read") (PVar "answer")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeReads")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeReads")))))
(DTypeSig false "elsewhere" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "elsewhere" ((PVar "ctx") (PVar "key")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EFieldAccess (EVar "ctx") "reader")) (EVar "key")))))
(DTypeSig false "originIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "originIn" ((PVar "ctx") (PVar "hidden") (PVar "slot")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadOrigin") (EVar "hidden")) (EVar "slot"))) (EApp (EVar "GotKey") (EVar "found"))) (ELit LUnit))) (DoExpr (EVar "found"))))
(DTypeSig false "membersIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "membersIn" ((PVar "ctx") (PVar "hidden") (PVar "mid")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadMembers") (EVar "hidden")) (EVar "mid"))) (EApp (EVar "GotRows") (EVar "rows"))) (ELit LUnit))) (DoExpr (EVar "rows"))))
(DTypeSig false "labelsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "labelsIn" ((PVar "ctx") (PVar "mid")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadLabels") (EVar "mid"))) (EApp (EVar "GotPairs") (EVar "labels"))) (ELit LUnit))) (DoExpr (EVar "labels"))))
(DTypeSig false "typesIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typesIn" ((PVar "ctx") (PVar "slot")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadTypes") (EVar "slot"))) (EApp (EVar "GotNames") (EVar "keys"))) (ELit LUnit))) (DoExpr (EVar "keys"))))
(DTypeSig false "ctorsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadCtors") (EVar "key"))) (EApp (EVar "GotNames") (EVar "ctors"))) (ELit LUnit))) (DoExpr (EVar "ctors"))))
(DTypeSig false "methodsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "methodsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadMethods") (EVar "key"))) (EApp (EVar "GotPairs") (EVar "methods"))) (ELit LUnit))) (DoExpr (EVar "methods"))))
(DTypeSig false "takesFields" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "takesFields" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadRecord") (EVar "key"))) (EApp (EVar "GotFlag") (EVar "named"))) (ELit LUnit))) (DoExpr (EVar "named"))))
(DTypeSig false "applyScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeCtors" (PVar "key") (PVar "ctors"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")) (EVar "ctors")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "InterfaceMethods" (PVar "key") (PVar "methods"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")) (EVar "methods")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "RecordCtor" (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")) (ELit LUnit)))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "EffectLabel" (PVar "mid") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "name") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeOrigin" (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Origin" (PVar "hidden") (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot")) (EVar "key")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Member" (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "perMod") (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "ns") (EVar "name") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid"))))))))
(DData Private "W" () ((variant "W" (ConPos (TyCon "Ctx") (TyCon "String") (TyCon "String") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "bump" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "bump" ((PVar "ctx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 1)))))
(DTypeSig false "hmGetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "hmGetC" ((PVar "ctx") (PVar "m") (PVar "k")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "m")))))
(DTypeSig false "hmSetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyFun (TyVar "v") (TyCon "Unit"))))))
(DFunDef false "hmSetC" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "k")) (EVar "v")) (EVar "m")))))
(DTypeSig false "nextFresh" (TyFun (TyCon "Ctx") (TyCon "Int")))
(DFunDef false "nextFresh" ((PVar "ctx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "fresh")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")))))
(DTypeSig false "withUri" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withUri" ((PVar "uri") (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))
(DTypeSig false "dummyLoc" (TyFun (TyCon "String") (TyCon "Loc")))
(DFunDef false "dummyLoc" ((PVar "uri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "headIsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "headIsUpper" ((PVar "s")) (EMatch (EApp (EApp (EVar "arrayGet") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "isUpper") (EVar "c"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "patBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "patBinders" (PWild (PCon "PVar" (PVar "x") (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (EListLit) (EListLit (ETuple (EVar "x") (EVar "l")))))
(DFunDef false "patBinders" (PWild (PCon "PWild")) (EListLit))
(DFunDef false "patBinders" (PWild (PCon "PLit" PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "a")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "b"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EVar "l")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" (PWild (PCon "PRng" PWild PWild PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "recFieldBinders") (EVar "fb"))) (EVar "fields")))
(DFunDef false "patBinders" ((PVar "fb") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig false "recFieldBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "recFieldBinders" (PWild (PCon "RecPatField" (PVar "name") (PVar "l") PWild (PCon "None"))) (EListLit (ETuple (EVar "name") (EVar "l"))))
(DFunDef false "recFieldBinders" ((PVar "fb") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig false "letBindSite" (TyFun (TyCon "Loc") (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "letBindSite" ((PVar "loc") (PCon "LetBind" (PVar "n") PWild (PVar "site") PWild)) (ETuple (EVar "n") (EApp (EApp (EVar "realLocOr") (EVar "loc")) (EVar "site"))))
(DTypeSig false "realLocOr" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "realLocOr" ((PVar "fb") (PAs "l" (PCon "Loc" PWild (PVar "line") PWild PWild PWild))) (EIf (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EVar "l") (EVar "fb")))
(DTypeSig false "endToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "endToken" ((PVar "name") (PCon "Loc" (PVar "uri") PWild PWild (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "el")) (EBinOp "-" (EVar "ec") (EApp (EVar "stringLength") (EVar "name")))) (EVar "el")) (EVar "ec")))
(DTypeSig false "headToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "headToken" ((PVar "name") (PCon "Loc" (PVar "uri") (PVar "sl") (PVar "sc") PWild PWild)) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "sl")) (EBinOp "-" (EVar "end") (EApp (EVar "stringLength") (EApp (EVar "lastSegment") (EVar "name"))))) (EVar "sl")) (EVar "end")))))
(DTypeSig false "lastSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastSegment" ((PVar "name")) (EMatch (EApp (EVar "splitLastL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple PWild (PVar "bare"))) () (EVar "bare")) (arm (PCon "None") () (EVar "name"))))
(DTypeSig false "lookupScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupScope" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "frame") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "assocFind") (EVar "ctx")) (EVar "n")) (EVar "frame")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "assocFind" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "assocFind" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "recordDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig false "recordRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig false "recordLoose" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordLoose" ((PVar "w") (PVar "key") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig false "pushLoose" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Bool") (TyCon "Unit")))))))
(DFunDef false "pushLoose" ((PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild) (PVar "key") (PVar "name") (PVar "at") (PVar "isBinder")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EVar "ctx") "span"))) (DoLet false false (PVar "use") (ERecordCreate "LooseUse" ((fa "luKey" (EVar "key")) (fa "luName" (EApp (EVar "lastSegment") (EVar "name"))) (fa "luUri" (EVar "uri")) (fa "luFirst" (EVar "first")) (fa "luLast" (EVar "last")) (fa "luAt" (EVar "at")) (fa "luBinder" (EVar "isBinder"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "looseIn")) (EVar "uri")) (EVar "use")))))
(DTypeSig false "recordInert" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordInert" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "inertKey")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig false "pushRow" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyCon "Unit"))))))
(DFunDef false "pushRow" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (EApp (EVar "Ref") (EListLit (EVar "row")))))))
(DTypeSig false "recordUse" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordUse" ((PVar "w") (PVar "ns") (PVar "name") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "ns")) (EVar "name"))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClash") (EVar "w")) (EVar "ns")) (EVar "name")) (EVar "loc")))))
(DTypeSig false "recordClash" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordClash" ((PAs "w" (PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild)) (PVar "ns") (PVar "name") (PVar "loc")) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc"))) (EApp (EApp (EApp (EVar "clashKeys") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "clashKeys" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clashKeys" ((PAs "w" (PCon "W" (PVar "ctx") PWild PWild PWild PWild (PVar "clash"))) (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLastL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare")))) (arm PWild () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "clash")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name")))))))
(DTypeSig false "pushDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "defSiteId") (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDefFresh") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))))))))
(DTypeSig false "pushDefFresh" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDefFresh" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig false "defSiteId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))
(DFunDef false "defSiteId" ((PVar "key") (PVar "uri") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig false "pushRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig false "pushOcc" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushOcc" ((PVar "ctx") (PVar "uri") (PVar "loc") (PVar "key")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "loc") (EVar "key")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "loc") (EVar "key"))))))))
(DTypeSig false "resolveIn" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "resolveIn" ((PVar "w") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "extKey") (EVar "ns")) (EVar "name")))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "lookupIn" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupIn" ((PAs "w" (PCon "W" (PVar "ctx") PWild PWild (PVar "useEnv") PWild PWild)) (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLastL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EApp (EApp (EVar "qualifiedKey") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare"))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "useEnv")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "prelude")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))))))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "qualifiedKey" ((PVar "w") (PVar "nss") (PVar "q") (PVar "bare")) (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EVar "nss")) (EVar "q")) (EVar "bare")) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Some") (EVar "key"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "qualifiedKeys" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "qualifiedKeys" ((PCon "W" (PVar "ctx") (PVar "me") PWild PWild (PVar "aliasM") PWild) (PVar "nss") (PVar "q") (PVar "bare")) (EBlock (DoLet false true (PVar "keyIn") (ELam ((PVar "m")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "m")) (EVar "ns")) (EVar "bare")))) (EVar "nss")))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EVar "keyIn")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "aliasM")) (EVar "q"))))))))
(DTypeSig false "resolveIface" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "resolveIface" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsIface")) (EVar "name")))
(DTypeSig false "ifaceModId" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceModId" ((PVar "w") (PVar "ifaceName")) (EApp (EVar "keyModId") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "ifaceName"))))
(DTypeSig false "keyModId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyModId" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") PWild) () (EVar "mid")) (arm (PList) () (EVar "k"))))
(DTypeSig false "walkExpr" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" (PWild PWild PWild (PCon "EVar" (PLit (LString "_")))) (ELit LUnit))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVar" (PVar "n"))) (EIf (EApp (EVar "headIsUpper") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EApp (EApp (EVar "upperNamespace") (EVar "w")) (EVar "n"))) (EVar "n")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "n"))) (EVar "curLoc"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "lookupScope") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "n")) (EVar "scope")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "curLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsVal")) (EVar "n")) (EVar "curLoc")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "e2")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EMethodRef "map") (EApp (EVar "letBindSite") (EVar "curLoc"))) (EVar "binds")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EFieldAccess" (PVar "e0") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "walkFieldAccess") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")) (EVar "f")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "walkGuardArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "e0") (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "con")) (EApp (EApp (EVar "headToken") (EVar "con")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EMapLit" (PVar "name") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ESetLit" (PVar "name") (PVar "es"))) (EBlock (DoExpr (EIf (EApp (EApp (EApp (EVar "isRecordBrace") (EVar "w")) (EVar "name")) (EVar "es")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordPunLabel") (EVar "w"))) (EVar "es")))) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "es")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EBinOp" (PVar "op") PWild PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EUnOp" (PVar "op") PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "unaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "ESection" (PVar "s")))) (EBlock (DoExpr (EApp (EApp (EVar "recordSection") (EVar "w")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "recordSection" (TyFun (TyCon "W") (TyFun (TyCon "Section") (TyCon "Unit"))))
(DFunDef false "recordSection" ((PVar "w") (POr (PCon "SecBare" (PVar "op") (PVar "at")) (PCon "SecRight" (PVar "op") PWild (PVar "at")) (PCon "SecLeft" PWild (PVar "op") (PVar "at")))) (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at")))
(DTypeSig true "binaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "binary"))) (EVar "op")))
(DTypeSig true "unaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "unary"))) (EVar "op")))
(DTypeSig false "recordOperator" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordOperator" ((PVar "w") (PVar "key") (PVar "at")) (EApp (EApp (EApp (EApp (EVar "pushRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "at")))
(DTypeSig false "upperNamespace" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "upperNamespace" ((PVar "w") (PVar "n")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "n"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EVar "nsVal") (EVar "nsCtor")))
(DTypeSig false "isRecordBrace" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "isRecordBrace" ((PVar "w") (PVar "name") (PVar "es")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "es"))) (EApp (EApp (EDictApp "all") (EVar "isNameExpr")) (EVar "es"))) (EApp (EApp (EApp (EVar "option'") (EVar "False")) (EApp (EVar "takesFields") (EApp (EVar "ctxOf") (EVar "w")))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "name")))))
(DTypeSig false "option'" (TyFun (TyVar "b") (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "b")))))
(DFunDef false "option'" ((PVar "fallback") (PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "x"))))
(DTypeSig false "isNameExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNameExpr" ((PVar "e")) (EApp (EVar "isSome") (EApp (EVar "nameExpr") (EVar "e"))))
(DTypeSig false "nameExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "nameExpr" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "loc"))))
(DFunDef false "nameExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" (PWild) (EVar "None"))
(DTypeSig false "recordPunLabel" (TyFun (TyCon "W") (TyFun (TyCon "Expr") (TyCon "Unit"))))
(DFunDef false "recordPunLabel" ((PVar "w") (PVar "e")) (EMatch (EApp (EVar "nameExpr") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "loc"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "Some") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))) (EVar "False"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "walkFieldAccess" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "walkFieldAccess" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e0") (PVar "f")) (EMatch (EApp (EApp (EVar "qualifierOf") (EVar "w")) (EApp (EVar "peelLoc") (EVar "e0"))) (arm (PCon "Some" (PVar "q")) () (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "nsVal") (EVar "nsMethod"))) (EVar "q")) (EVar "f")) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (arm (PCons (PVar "key") (PVar "others")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EVar "key")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "pushOcc") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc"))) (EVar "others"))) (arm (PCon "None") () (ELit LUnit)))))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))))
(DTypeSig false "recordMember" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "recordMember" ((PVar "w") (PVar "key") (PVar "f") (PVar "end")) (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EVar "end")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc")))))
(DTypeSig false "memberToken" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "memberToken" ((PVar "w") (PVar "f") (PVar "end")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EApp (EVar "uriOf") (EVar "w"))) (EVar "line")) (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "line")) (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EVar "end")))
(DTypeSig false "exprEnd" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "exprEnd" ((PCon "ELoc" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EApp (EVar "Some") (ETuple (EVar "el") (EVar "ec"))))
(DFunDef false "exprEnd" ((PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EVar "line") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EApp (EVar "exprEnd") (EVar "e"))))
(DFunDef false "exprEnd" (PWild) (EVar "None"))
(DTypeSig false "qualifierOf" (TyFun (TyCon "W") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "qualifierOf" (PWild (PCon "EVar" (PVar "a"))) (EIf (EApp (EVar "headIsUpper") (EVar "a")) (EApp (EVar "Some") (EVar "a")) (EVar "None")))
(DFunDef false "qualifierOf" (PWild PWild) (EVar "None"))
(DTypeSig false "peelLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "peelLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PVar "e")) (EVar "e"))
(DTypeSig false "walkEach" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Unit"))))))
(DFunDef false "walkEach" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "e") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkFields" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit"))))))
(DFunDef false "walkFields" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "f") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EMatch (ETuple (EApp (EVar "nameExpr") (EVar "e")) (EVar "e")) (arm (PTuple (PCon "Some" (PTuple (PVar "x") PWild)) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "f")))) (EBlock (DoExpr (EApp (EApp (EVar "recordPunLabel") (EVar "w")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))) (arm (PTuple PWild (PCon "ERecordUpdate" (PCon "EFieldAccess" PWild PWild PWild) (PVar "inner") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit"))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "scope") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PCon "PVar" (PVar "x") PWild PWild) (PVar "e")) (PCons (PCon "DoLet" (PCon "False") (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild PWild)) (PCon "EAnnot" (PCon "EVar" (PVar "z")) (PVar "ty")) PWild) (PVar "rest")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EVar "x") (EVar "z"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat"))) (EVar "scope"))) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoLet false false (PVar "rhsScope") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "rhsScope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "x"))) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "localOrValue" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "localOrValue" ((PVar "w") (PVar "scope") (PVar "n")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EApp (EApp (EApp (EVar "lookupScope") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "n")) (EVar "scope"))))
(DTypeSig false "walkArms" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit"))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuardArms" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Unit"))))))
(DFunDef false "walkGuardArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuards" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "walkGuards" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "walkBinds" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))))
(DFunDef false "walkBinds" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLaterHeads") (EVar "w")) (EVar "scope")) (EVar "n")) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "clauses"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "recordLaterHeads" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "recordLaterHeads" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "recordLaterHeads" ((PVar "w") (PVar "scope") (PVar "n") (PCons PWild (PVar "later"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "n"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam (PWild) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "n")))) (EVar "later")))))
(DTypeSig false "walkClauses" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkPat" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "walkPat" ((PVar "w") (PVar "curLoc") (PVar "p")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc"))) (EApp (EVar "patAnnotTys") (EVar "p")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))
(DTypeSig false "walkPatNames" (TyFun (TyCon "W") (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "walkPatNames" (PWild (PCon "PVar" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PWild")) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PLit" PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PRng" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "b")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAnn" (PVar "p") PWild)) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PCon" (PVar "c") PWild (PVar "ps")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DTypeSig false "recordPatHead" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordPatHead" ((PVar "w") (PVar "loc") (PVar "c")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "c")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "c"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))))
(DTypeSig false "walkFieldPat" (TyFun (TyCon "W") (TyFun (TyCon "RecPatField") (TyCon "Unit"))))
(DFunDef false "walkFieldPat" ((PVar "w") (PCon "RecPatField" (PVar "f") (PVar "loc") PWild (PVar "pat"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (DoLet false false (PVar "token") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EApp (EApp (EVar "headToken") (EVar "f")) (EVar "loc")))) (DoLet false false (PVar "known") (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0)))) (DoExpr (EMatch (EVar "pat") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "f")) (EIf (EVar "known") (EApp (EVar "Some") (EVar "token")) (EVar "None"))) (EVar "False"))) (arm (PCon "Some" (PVar "p")) () (EBlock (DoExpr (EIf (EVar "known") (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "key")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "token")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))))))
(DTypeSig false "startLineOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startLineOf" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig false "walkTy" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Ty") (TyCon "Unit")))))
(DFunDef false "walkTy" ((PVar "w") (PVar "curLoc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "TyCon" ((rf "tyConName" (PVar "name")) (rf "tyConLoc" (PVar "mloc"))) false)) (EMatch (EVar "mloc") (arm PWild ((GBool (EApp (EVar "isTupleHead") (EVar "name")))) (ELit LUnit)) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "name"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))) (EVar "name"))))) (clause ((PCon "TyVar" (PVar "a"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "a"))) (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EVar "ts"))) (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "c") "constraintHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EFieldAccess (EVar "c") "constraintArgs")))))) (EVar "cs"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyNamed" (PVar "label") (PVar "t") (PVar "domain"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkEffect") (EVar "w"))) (EApp (EMethodRef "toList") (EVar "domain")))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))))) (clause ((PCon "TyAuth" (PVar "terms") PWild)) (EApp (EApp (EDictApp "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "isTupleHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleHead" ((PVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "__tuple"))) (EVar "name")))
(DTypeSig false "walkEffect" (TyFun (TyCon "W") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "walkEffect" ((PVar "w") (PRec "EffAtomTy" ((rf "eatLabel" None) (rf "eatLoc" None) (rf "eatParam" None)) true)) (EBlock (DoExpr (EMatch (EVar "eatLoc") (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel"))) (EVar "eatLabel"))) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel")) (EApp (EApp (EVar "headToken") (EVar "eatLabel")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "eatParam")))))
(DTypeSig false "walkTerm" (TyFun (TyCon "W") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))
(DFunDef false "walkTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild))) (ELit LUnit))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPIn" (PVar "l") PWild PWild)) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "l"))) (EVar "l")))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "n")))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "value")))))) (EVar "axes")))
(DTypeSig false "walkTyParams" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit")))))
(DFunDef false "walkTyParams" ((PVar "w") (PVar "names") (PVar "kinds")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "names"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkKind") (EVar "w"))) (EApp (EApp (EDictApp "flatMap") (EMethodRef "toList")) (EVar "kinds"))))))
(DTypeSig false "walkKind" (TyFun (TyCon "W") (TyFun (TyCon "KindAnn") (TyCon "Unit"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindType")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Type"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindEffect")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Effect"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindAuthority" (PVar "label") PWild PWild (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Authority")))) (DoExpr (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "label")) (EApp (EApp (EVar "endToken") (EVar "label")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "label"))) (EVar "label")))))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "b")))))
(DTypeSig false "recordIfaceMention" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordIfaceMention" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "name")))) (EVar "name")))
(DTypeSig false "walkTys" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))
(DFunDef false "walkTys" ((PVar "w") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "t") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mkNamedFrame" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkNamedFrame" ((PVar "w") (PVar "binds")) (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EListLit)) (EVar "binds")))
(DTypeSig false "mkNamedFrameGo" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "mkNamedFrameGo" (PWild (PVar "acc") (PList)) (EApp (EVar "reverseList") (EVar "acc")))
(DFunDef false "mkNamedFrameGo" ((PVar "w") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "assocFind") (EApp (EVar "ctxOf") (EVar "w"))) (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "key")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "n")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EVar "acc")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "mkOneLocal") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "recordLocal" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordLocal" ((PAs "w" (PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild)) (PVar "key") (PVar "name") (PVar "loc")) (EIf (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "True"))))))
(DTypeSig false "mkOneLocal" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkOneLocal" ((PAs "w" (PCon "W" (PVar "ctx") (PVar "mid") PWild PWild PWild PWild)) (PVar "name") (PVar "loc")) (EBlock (DoLet false false (PVar "fid") (EApp (EVar "nextFresh") (EVar "ctx"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString "local"))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fid")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "loc"))) (DoExpr (ETuple (EVar "name") (EVar "key")))))
(DTypeSig false "ctxOf" (TyFun (TyCon "W") (TyCon "Ctx")))
(DFunDef false "ctxOf" ((PCon "W" (PVar "ctx") PWild PWild PWild PWild PWild)) (EVar "ctx"))
(DTypeSig false "uriOf" (TyFun (TyCon "W") (TyCon "String")))
(DFunDef false "uriOf" ((PCon "W" PWild PWild (PVar "uri") PWild PWild PWild)) (EVar "uri"))
(DTypeSig false "locWithUriOf" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "locWithUriOf" ((PVar "w") (PVar "l")) (EApp (EApp (EVar "withUri") (EApp (EVar "uriOf") (EVar "w"))) (EVar "l")))
(DTypeSig false "ppNameLoc" (TyFun (TyCon "PropParam") (TyTuple (TyCon "String") (TyCon "Loc"))))
(DFunDef false "ppNameLoc" ((PCon "PropParam" (PVar "n") (PVar "l") PWild PWild)) (ETuple (EVar "n") (EVar "l")))
(DTypeSig false "ifName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DData Private "DefEntry" () ((variant "DefEntry" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Loc") (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig false "collectDefs" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))
(DFunDef false "collectDefs" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EVar "uri")) (EVar "p"))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defsOfDecl") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoLet false false (PVar "site") (ERecordCreate "Declared" ((fa "dcKey" (ELit (LString ""))) (fa "dcNs" (EVar "nsVal")) (fa "dcName" (ELit (LString ""))) (fa "dcModule" (EVar "mid")) (fa "dcOwner" (EApp (EVar "declOwner") (EVar "d"))) (fa "dcUri" (EVar "uri")) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "True")) (fa "dcPublic" (EVar "False")) (fa "dcForm" (EVar "FormSignature")) (fa "dcFirst" (EApp (EVar "declPosLine") (EVar "p"))) (fa "dcLast" (EApp (EVar "declPosEndLine") (EVar "p")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "declareSignature") (EVar "ctx")) (EVar "expSet")) (EVar "site")) (EVar "d"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "declareEntry") (EVar "ctx")) (EVar "site")) (EApp (EVar "isInterface") (EVar "d")))) (EVar "entries"))) (DoExpr (EBinOp "++" (EVar "entries") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "declareSignature" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Declared") (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "declareSignature" ((PVar "ctx") (PVar "expSet") (PVar "site") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" (PVar "pub") (PVar "n") PWild PWild) () (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "site") "dcModule")) (EVar "nsVal")) (EVar "n"))) (fa "dcName" (EVar "n")) (fa "dcPublic" (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bareDecl") (EVar "inner")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig false "declareEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyFun (TyCon "Bool") (TyFun (TyCon "DefEntry") (TyCon "Unit"))))))
(DFunDef false "declareEntry" ((PVar "ctx") (PVar "site") (PVar "iface") (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") (PVar "loc") (PVar "pub") (PVar "exact"))) (EIf (EBinOp "/=" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EVar "key")) (fa "dcNs" (EVar "ns")) (fa "dcName" (EVar "name")) (fa "dcOwner" (EIf (EApp (EVar "isMember") (EVar "ns")) (EFieldAccess (EVar "site") "dcOwner") (EVar "None"))) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "exact")) (fa "dcPublic" (EVar "pub")) (fa "dcForm" (EIf (EBinOp "&&" (EVar "iface") (EBinOp "==" (EVar "ns") (EVar "nsTy"))) (EVar "FormInterface") (EVar "FormPlain")))))) (ELit LUnit)))
(DTypeSig false "declare" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyCon "Unit"))))
(DFunDef false "declare" ((PVar "ctx") (PVar "row")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "declared")) (EBinOp "::" (EVar "row") (EUnOp "!" (EFieldAccess (EVar "ctx") "declared")))))))
(DTypeSig false "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isMember" ((PVar "ns")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ns") (EVar "nsCtor")) (EBinOp "==" (EVar "ns") (EVar "nsField"))) (EBinOp "==" (EVar "ns") (EVar "nsMethod"))))
(DTypeSig false "declOwner" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declOwner" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataName" None)) true) () (EApp (EVar "Some") (EVar "dataName"))) (arm (PRec "DNewtype" ((rf "newtypeName" None)) true) () (EApp (EVar "Some") (EVar "newtypeName"))) (arm (PRec "DInterface" ((rf "name" None) (rf "methods" PWild)) true) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "valuePub" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "valuePub" (PWild PWild (PCon "True") PWild) (EVar "True"))
(DFunDef false "valuePub" ((PVar "ctx") (PVar "expSet") (PCon "False") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "expSet")) (EVar "n"))))
(DTypeSig false "collectExportedValues" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "collectExportedValues" ((PVar "ctx") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "collectExpValGo") (EVar "ctx")) (EVar "s")) (EVar "decls"))) (DoExpr (EVar "s"))))
(DTypeSig false "collectPreludeValues" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "collectPreludeValues" ((PVar "ctx") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "collectExportedValues") (EVar "ctx")) (EVar "decls"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "noteExtern") (EVar "ctx")) (EVar "s"))) (EVar "decls")) (ELit LUnit))) (DoExpr (EVar "s"))))
(DTypeSig false "noteExtern" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteExtern" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" None)) true)) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "edName")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "collectExpValGo" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "collectExpValGo" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DTypeSig" (PCon "True") (PVar "n") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DFunDef" (PCon "True") (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PCon "True")) (rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DLetGroup" (PCon "True") (PVar "binds")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "collectLetNames") (EVar "ctx")) (EVar "s")) (EVar "binds"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "inner") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "collectLetNames" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit")))))
(DFunDef false "collectLetNames" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "nameLocOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyCon "Loc"))))
(DFunDef false "nameLocOf" ((PVar "uri") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))) (arm (PCon "None") () (EApp (EVar "dummyLoc") (EVar "uri")))))
(DTypeSig false "defsOfDecl" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "defsOfDecl" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "arg40") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DTypeSig" PWild PWild PWild PWild)) (EListLit)) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letGroupDef") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub"))) (EVar "binds"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EApp (EVar "dataIsPub") (EVar "vis"))) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "variants"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EApp (EVar "ctorsPub") (EVar "vis"))) (EVar "variants")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p"))))))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EListLit (EVar "con"))))) (DoLet false false (PVar "site") (EApp (EVar "childSite") (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))) (DoExpr (EListLit (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "False")) (EVar "nsCtor")) (EVar "con")) (EVar "site")))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsEffect")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsEffect")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoLet false false (PVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsIface")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "InterfaceMethods") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "ifName") (EVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m")))))) (EVar "methods"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EBinOp "::" (EVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "methods")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))))))) (clause ((PRec "DImpl" () true)) (EListLit)) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "arg40"))))
(DTypeSig false "letGroupDef" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "LetBind") (TyCon "DefEntry")))))))))
(DFunDef false "letGroupDef" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "fallback") (PVar "pub") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "loc")) (EApp (EApp (EVar "letBindSite") (EVar "fallback")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc"))) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))))
(DTypeSig false "variantDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "variantDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "variants") (PVar "locs0")) (ELetGroup ((lgb "def" (clause ((PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ns")) (EVar "name")) (EVar "site")))) (lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "True"))) (PVar "rest")) (PVar "locs")) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "fields"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EVar "None")) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "False"))) (PVar "rest")) (PVar "locs")) (EBlock (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EListLit)) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConPos" PWild)) (PVar "rest")) (PVar "locs")) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))) (lgb "zipFields" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "None")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EListLit)))) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "l")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EVar "ls")))))) (EApp (EApp (EVar "go") (EVar "variants")) (EVar "locs0"))))
(DTypeSig false "childSite" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "childSite" ((PCons (PVar "l") PWild)) (EVar "l"))
(DFunDef false "childSite" ((PList)) (EVar "None"))
(DTypeSig false "memberDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "DefEntry"))))))))))
(DFunDef false "memberDef" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "ns")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "site"))) (EVar "pub")) (EApp (EVar "isSome") (EVar "site")))))
(DTypeSig false "methodDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "methodDefs" (PWild PWild PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EListLit))))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "c") (PVar "cs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EVar "cs"))))
(DTypeSig false "emitDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "DefEntry") (TyCon "DefEntry")))))
(DFunDef false "emitDef" ((PVar "ctx") (PVar "uri") (PAs "d" (PCon "DefEntry" PWild PWild (PVar "key") (PVar "loc") PWild (PVar "exact")))) (EBlock (DoExpr (EIf (EVar "exact") (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))) (DoExpr (EVar "d"))))
(DTypeSig false "dataIsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataIsPub" ((PCon "VisPrivate")) (EVar "False"))
(DFunDef false "dataIsPub" (PWild) (EVar "True"))
(DTypeSig false "ctorsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "ctorsPub" ((PCon "VisPublic")) (EVar "True"))
(DFunDef false "ctorsPub" (PWild) (EVar "False"))
(DTypeSig false "walkDecls" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkDecls" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkDecls" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "rest")))))
(DTypeSig false "openSpan" (TyFun (TyCon "W") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))
(DFunDef false "openSpan" ((PVar "w") (PVar "p")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoLet false false (PVar "lines") (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "spans")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "lines")))))
(DTypeSig false "recordAlias" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "recordAlias" ((PVar "w") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None) (rf "tyAliasRhs" None)) true) () (EMatch (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "tyAliasRhs")) (arm (PCon "Some" (PVar "key")) () (EBlock (DoLet false false (PCon "W" (PVar "ctx") (PVar "mid") PWild PWild PWild PWild) (EVar "w")) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "aliases")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "tyAliasName"))) (EVar "key"))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig false "walkSurface" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkSurface" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkSurface" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "rest")))))
(DTypeSig false "recordSigName" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordSigName" ((PVar "w") (PVar "decl0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EBlock (DoLet false false (PCon "W" (PVar "ctx") (PVar "mid") (PVar "uri") PWild PWild PWild) (EVar "w")) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "uri")) (EVar "loc"))))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "childLocsOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "childLocsOf" ((PVar "uri") (PVar "p")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapChildLoc") (EVar "uri"))) (EApp (EVar "declPosChildLocs") (EVar "p"))))
(DTypeSig false "mapChildLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "mapChildLoc" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "mapChildLoc" ((PVar "uri") (PCon "Some" (PVar "l"))) (EApp (EVar "Some") (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))))
(DTypeSig false "recordImplHeads" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))))
(DFunDef false "recordImplHeads" ((PVar "w") (PVar "x0") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "childLocsOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "implHeadsGo") (EVar "w")) (EApp (EApp (EVar "ifaceModId") (EVar "w")) (EVar "iface"))) (EVar "loc")) (EVar "methods")) (EVar "locs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "False")) (EVar "iface")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EApp (EApp (EMethodRef "map") (EApp (EVar "locWithUriOf") (EVar "w"))) (EApp (EVar "implIfaceLoc") (EVar "implSource"))))) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "headTypeKey") (EVar "w"))) (EVar "tys"))) (EApp (EApp (EVar "methodHeads") (EVar "methods")) (EVar "locs")))))) (clause (PWild) (ELit LUnit))) (lgb "methodHeads" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PList)) (EBinOp "::" (ETuple (EVar "n") (EVar "loc")) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EListLit)))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "l"))) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EVar "ls")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "pushInstance" (TyFun (TyCon "W") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "Unit"))))))))
(DFunDef false "pushInstance" ((PVar "w") (PVar "derived") (PVar "iface") (PVar "loc") (PVar "types") (PVar "methods")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EVar "ctx") "span"))) (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "impls")) (EBinOp "::" (ERecordCreate "ImplSite" ((fa "isIface" (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (fa "isTypes" (EVar "types")) (fa "isUri" (EApp (EVar "uriOf") (EVar "w"))) (fa "isLoc" (EVar "loc")) (fa "isMethods" (EVar "methods")) (fa "isDerived" (EVar "derived")) (fa "isFirst" (EVar "first")) (fa "isLast" (EVar "last")))) (EUnOp "!" (EFieldAccess (EVar "ctx") "impls")))))))
(DTypeSig false "headTypeKey" (TyFun (TyCon "W") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "headTypeKey" ((PVar "w") (PRec "TyCon" ((rf "tyConName" (PVar "name"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyApp" (PVar "f") PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "f")))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "t")))
(DFunDef false "headTypeKey" (PWild PWild) (EVar "None"))
(DTypeSig false "recordInstances" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "recordInstances" ((PVar "w") (PVar "loc") (PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None)) true) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordImplIfaceUse") (EVar "w")) (EVar "iface")) (EApp (EVar "implIfaceLoc") (EVar "implSource")))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys"))))) (arm (PRec "DData" ((rf "dataName" None) (rf "dataDerives" None)) true) () (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "dataName"))) (EVar "dataDerives"))) (arm (PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeDerives" None)) true) () (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "newtypeName"))) (EVar "newtypeDerives"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "recordDerive" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "DeriveRef") (TyCon "Unit")))))
(DFunDef false "recordDerive" ((PVar "w") PWild (PCon "DeriveRef" (PVar "iface") (PCon "None"))) (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EVar "iface")))
(DFunDef false "recordDerive" ((PVar "w") (PVar "tyName") (PCon "DeriveRef" (PVar "iface") (PCon "Some" (PVar "l")))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "True")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "tyName")))) (EListLit)))))
(DTypeSig false "implHeadsGo" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit")))))))
(DFunDef false "implHeadsGo" ((PVar "w") (PVar "ifaceMid") (PVar "loc") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PList)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EListLit))))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PCons (PVar "c") (PVar "cs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "c")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "cs"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "recordImplIfaceUse" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "recordImplIfaceUse" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "recordImplIfaceUse" ((PVar "w") (PVar "iface") (PCon "Some" (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "recordRef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EApp (EVar "uriOf") (EVar "w"))) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))))
(DTypeSig false "ifaceTyKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceTyKey" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") (PCons PWild (PCons (PVar "name") PWild))) () (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (arm PWild () (EVar "k"))))
(DTypeSig false "childLocOr" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Loc"))))
(DFunDef false "childLocOr" ((PVar "fb") (PCon "None")) (EVar "fb"))
(DFunDef false "childLocOr" (PWild (PCon "Some" (PVar "l"))) (EVar "l"))
(DTypeSig false "recordImplHead" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImplHead" ((PVar "w") (PVar "ifaceMid") (PVar "n") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "recordDef") (EApp (EVar "ctxOf") (EVar "w"))) (EApp (EApp (EApp (EVar "mkKey") (EVar "ifaceMid")) (EVar "nsMethod")) (EVar "n"))) (EApp (EVar "uriOf") (EVar "w"))) (EVar "loc")))
(DTypeSig false "walkDeclBody" (TyFun (TyCon "W") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "walkDeclBody" ((PVar "w") (PVar "x0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild (PVar "pats") (PVar "body") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTypeSig" PWild PWild (PVar "ty") PWild)) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty")) (rf "edBinds" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "b")) (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EListLit (ELit (LString "bind")) (EFieldAccess (EVar "b") "ebHost"))))) (EVar "edBinds"))))) (clause ((PAs "d" (PRec "DData" ((rf "dataParams" None) (rf "dataParamKinds" None) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "dataParams")) (EVar "dataParamKinds"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkCtorBinders") (EVar "w"))) (EVar "dataCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkVariants") (EVar "w")) (EVar "loc")) (EVar "variants"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeParams" None) (rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" (PVar "fieldTy"))) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "newtypeParams")) (EVar "newtypeParamKinds"))) (DoExpr (EApp (EApp (EVar "walkCtorBinders") (EVar "w")) (EVar "newtypeCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "fieldTy"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasParams" None) (rf "tyAliasParamKinds" None) (rf "tyAliasRhs" (PVar "rhs"))) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "tyAliasParams")) (EVar "tyAliasParamKinds"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "rhs"))))) (clause ((PCon "DEffect" PWild PWild (PVar "domain") (PVar "axes") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EApp (EMethodRef "toList") (EVar "domain")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "axis") (PVar "kind"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "kind")))))) (EVar "axes"))))) (clause ((PCon "DUse" PWild (PVar "path") (PVar "useLoc"))) (EApp (EApp (EApp (EVar "walkImport") (EVar "w")) (EApp (EApp (EVar "withUri") (EApp (EVar "uriOf") (EVar "w"))) (EVar "useLoc"))) (EVar "path"))) (clause ((PRec "DInterface" ((rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "typarams")) (EVar "typaramKinds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "s") "superHead"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EFieldAccess (EVar "s") "superParams")))))) (EVar "supers"))) (DoExpr (EApp (EApp (EApp (EVar "walkIfaceMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PAs "d" (PRec "DImpl" ((rf "reqs" None) (rf "methods" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkRequire") (EVar "w")) (EVar "loc"))) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EVar "walkImplMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "PropParam" PWild PWild PWild (PVar "ty"))) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty")))) (EVar "params"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EMethodRef "map") (EVar "ppNameLoc")) (EVar "params")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "body"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "binds"))) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EBinOp ">>" (EVar "attributeName") (EApp (EVar "recordInert") (EVar "w")))) (EVar "attrs"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "attributeName" (TyFun (TyCon "Attr") (TyCon "String")))
(DFunDef false "attributeName" ((PCon "AttrDeprecated" PWild)) (ELit (LString "deprecated")))
(DFunDef false "attributeName" ((PCon "AttrInline")) (ELit (LString "inline")))
(DFunDef false "attributeName" ((PCon "AttrMustUse")) (ELit (LString "must_use")))
(DFunDef false "attributeName" ((PCon "AttrNoInline")) (ELit (LString "noinline")))
(DTypeSig false "walkCtorBinders" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Unit"))))
(DFunDef false "walkCtorBinders" ((PVar "w") (PVar "binders")) (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "binders"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))) (EVar "binders"))))
(DTypeSig false "walkRequire" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Require") (TyCon "Unit")))))
(DFunDef false "walkRequire" ((PVar "w") (PVar "loc") (PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "r") "requireHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EFieldAccess (EVar "r") "requireArgs")))))
(DTypeSig false "walkVariants" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Unit")))))
(DFunDef false "walkVariants" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Variant" PWild (PVar "payload")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPayload") (EVar "w")) (EVar "loc")) (EVar "payload"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkPayload" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "ConPayload") (TyCon "Unit")))))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConPos" (PVar "tys"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys")))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "walkFieldTys") (EVar "w")) (EVar "loc")) (EVar "fields")))
(DTypeSig false "walkFieldTys" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Unit")))))
(DFunDef false "walkFieldTys" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Field" PWild (PVar "ty")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkIfaceMethods" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))
(DFunDef false "walkIfaceMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "IfaceMethod" PWild (PVar "ty") (PVar "mdef") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "walkMethodDefault") (EVar "w")) (EVar "loc")) (EVar "mdef"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkMethodDefault" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyCon "Unit")))))
(DFunDef false "walkMethodDefault" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "walkMethodDefault" ((PVar "w") (PVar "loc") (PCon "Some" (PCon "MethodDefault" (PVar "clauses")))) (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "clauses")))
(DTypeSig false "walkImplMethods" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Unit")))))
(DFunDef false "walkImplMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" PWild (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "addOwnToEnv" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit"))))))
(DFunDef false "addOwnToEnv" ((PVar "ctx") (PVar "useEnv") (PVar "clash") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "useEnv")) (EVar "slot")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "clash")) (EVar "slot")) (EListLit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerOwnExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerReExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls")))))
(DTypeSig false "registerOwnExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit")))))
(DFunDef false "registerOwnExports" ((PVar "ctx") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whenPub") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (EVar "pub"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "whenPub" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "True")) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "False")) (EIf (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (ELit LUnit)))
(DTypeSig false "addPrivate" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addPrivate" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "True")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey")))
(DTypeSig false "originFor" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "originFor" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "ns") (PVar "o")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "slot")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EVar "ctx") "sibs")) (EVar "me")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "True")) (EVar "slot"))) (arm (PCon "ExportedView") () (EVar "None"))))))))
(DTypeSig false "addExport" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addExport" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "False")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsEffect")) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "EffectLabel") (EVar "mid")) (EVar "name")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addTypeOrigin" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "addTypeOrigin" ((PVar "ctx") (PVar "slot") (PVar "originKey")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "originKey")))) (EVar "known"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeOrigin") (EVar "slot")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "addEntry" ((PVar "ctx") (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EDictApp "flat")) (EVar "slot")) (EApp (EVar "Some") (EVar "slot"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "Origin") (EVar "hidden")) (EVar "slot")) (EVar "originKey"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EApp (EApp (EVar "addTypeOrigin") (EVar "ctx")) (EVar "slot")) (EVar "originKey")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EApp (EApp (EVar "Member") (EVar "hidden")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))))))
(DTypeSig false "registerReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerReExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EMatch (EApp (EVar "reExportPaths") (EVar "decls")) (arm (PList) () (ELit LUnit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "rowsOf") (EApp (EApp (EVar "reExportRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "slotOf") (EApp (EVar "carriedSlot") (EVar "ctx"))) (DoLet false true (PVar "ownSlot") (ELam ((PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild)) (EIf (EVar "pub") (EApp (EVar "Some") (EApp (EVar "slotOf") (ETuple (EVar "ns") (EVar "name") (EVar "key")))) (EVar "None")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "ownSlot")) (EVar "ownDefs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "slotOf") (EVar "row"))) (EVar "own"))))) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "slotOf")) (EBinOp "<<" (EApp (EMethodRef "map") (EVar "slotOf")) (EVar "rowsOf"))) (EVar "rowsOf")) (EVar "paths")))))))))
(DTypeSig false "addExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "addExports" ((PVar "ctx") (PVar "mid") (PVar "rows")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ns") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))) (EVar "rows")))
(DTypeSig false "reExportPaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "reExportPaths" ((PVar "decls")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PCon "True") (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))) (EVar "decls")))
(DTypeSig false "carriedSlot" (TyFun (TyCon "Ctx") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "carriedSlot" ((PVar "ctx") (PTuple (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "ifaceKey") (EApp (EApp (EApp (EVar "mkKey") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name"))) (DoLet false false (PVar "space") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EIf (EBinOp "&&" (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "ifaceKey")))) (EVar "nsIface") (EVar "ns")))) (DoExpr (EApp (EApp (EVar "scopeSlot") (EVar "space")) (EVar "name")))))
(DTypeSig false "reExportRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLastL") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "plainNamespaces"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "reExportRows" ((PVar "ctx") (PVar "mid") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "memberReExports") (EVar "ctx")) (EVar "mid")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseWild" (PVar "srcPath"))) (EBlock (DoLet false false (PVar "srcMod") (EApp (EVar "joinDotL") (EVar "srcPath"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EVar "ctx")) (EVar "srcMod")) (EApp (EApp (EApp (EVar "membersIn") (EVar "ctx")) (EVar "False")) (EVar "srcMod"))) (EListLit)))))
(DFunDef false "reExportRows" (PWild PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "memberReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "memberReExports" ((PVar "ctx") (PVar "mid") (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "True") PWild PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "namespaces")) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EVar "ctx")) (EVar "mid")) (EVar "srcMod")) (EVar "o"))))
(DFunDef false "memberReExports" ((PVar "ctx") PWild (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "False") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "plainNamespaces")))
(DTypeSig false "exportedRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "exportedRows" ((PVar "ctx") (PVar "srcMod") (PVar "o")) (EApp (EMethodRef "filterMap") (ELam ((PVar "ns")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "ns") (EVar "o") (EVar "key")))) (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o")))))))
(DTypeSig false "namespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "namespaces" () (EBinOp "::" (EVar "nsCtor") (EVar "plainNamespaces")))
(DTypeSig false "plainNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "plainNamespaces" () (EListLit (EVar "nsVal") (EVar "nsTy") (EVar "nsIface") (EVar "nsMethod") (EVar "nsEffect")))
(DTypeSig false "surfaceRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "surfaceRows" ((PVar "ctx") (PVar "mid") (PVar "exported") (PVar "hidden")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild PWild (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EVar "key")) (ELit LUnit)))) (EVar "exported"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild PWild (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EVar "key")) (ELit LUnit)))) (EVar "hidden"))) (DoLet false true (PVar "holds") (ELam ((PVar "m")) (ELam ((PVar "ns")) (ELam ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "keys")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "ns")) (EVar "name")))))))) (DoLet false true (PVar "kept") (ELam ((PVar "hidesMethod")) (ELam ((PTuple (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "space")) (EApp (EApp (EApp (EVar "holds") (EVar "mid")) (EVar "space")) (EVar "name")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "key") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EVar "not") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EBinOp "&&" (EVar "hidesMethod") (EApp (EVar "own") (EVar "nsMethod")))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsVal")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EApp (EVar "own") (EVar "nsMethod"))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EBinOp "&&" (EApp (EVar "own") (EVar "nsTy")) (EBinOp "==" (EApp (EVar "own") (EVar "nsIface")) (EApp (EApp (EApp (EVar "holds") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name")))) (EApp (EVar "own") (EVar "ns")))))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EApp (EVar "kept") (EVar "False"))) (EVar "exported")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "kept") (EVar "True"))) (EVar "hidden"))))))
(DData Private "ImportScope" () ((variant "ImportScope" (ConNamed (field "impCtx" (TyCon "Ctx")) (field "impMe" (TyCon "String")) (field "impEnv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "impAlias" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impClash" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impTrack" (TyCon "Bool"))))) ())
(DTypeSig false "processImports" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "processImports" ((PVar "sc") (PVar "decls") (PVar "examples")) (EBlock (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "importRowKey")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importRows") (EVar "sc"))) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EVar "unboundRows") (EVar "sc")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "importLabelRows") (EVar "sc"))) (EVar "decls"))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EApp (EApp (EVar "qualifierAliases") (EBinOp "++" (EVar "decls") (EVar "examples"))) (EVar "decls"))))))
(DTypeSig false "bindImportRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "bindImportRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EVar "forEachUnit") (EVar "rows")) (ELam ((PTuple (PVar "ns") (PVar "l") (PVar "originKey"))) (EApp (EApp (EApp (EApp (EVar "bindImported") (EVar "sc")) (EVar "ns")) (EVar "l")) (EVar "originKey")))))
(DTypeSig false "importLabelRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importLabelRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) ((GBool (EBinOp "/=" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "key"))) (ETuple (EVar "nsEffect") (EVar "name") (EVar "key")))) (EApp (EApp (EVar "labelsIn") (EFieldAccess (EVar "sc") "impCtx")) (EApp (EVar "useModId") (EVar "path"))))) (arm PWild () (EListLit))))
(DTypeSig false "unboundRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "unboundRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EApp (EVar "importRowKey") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "importRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "importRowKey" ((PTuple (PVar "ns") (PVar "l") PWild)) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l")))
(DTypeSig false "importAliases" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "importAliases" (PWild (PList)) (ELit LUnit))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "srcPath") (PVar "alias")) PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")) (EBinOp "::" (EApp (EVar "joinDotL") (EVar "srcPath")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "importAliases" ((PVar "sc") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))
(DTypeSig false "importRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "importPathRows") (EVar "sc")) (EVar "path"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "importPathRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLastL") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "nm"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "importMemberRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseWild" (PVar "srcPath"))) (EApp (EApp (EVar "importWildRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath"))))
(DFunDef false "importPathRows" (PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "importMemberRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "importMemberRows" ((PVar "sc") (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "o") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PTuple (PVar "own") (PVar "ctors")) (EMatch (EVar "m") (arm (PCon "UseMember" PWild (PCon "True") PWild PWild) () (ETuple (EApp (EApp (EApp (EApp (EVar "importOneRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "o")))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EListLit))))) (DoExpr (EBinOp "++" (EVar "own") (EVar "ctors")))))
(DTypeSig false "typeCtorRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "typeCtorRows" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "o")) (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "typesIn") (EVar "ctx")) (EVar "slot"))) (DoLet false false (PVar "named") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "slot")))) (EVar "types")) (EListLit (EVar "slot")) (EVar "types"))) (DoLet false false (PVar "homes") (EApp (EApp (EMethodRef "map") (EVar "keyModId")) (EVar "named"))) (DoLet false true (PVar "rowOf") (ELam ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsCtor")) (EVar "c"))) (ELam ((PVar "key")) (EIf (EApp (EApp (EDictApp "elem") (EApp (EVar "keyModId") (EVar "key"))) (EVar "homes")) (EApp (EVar "Some") (ETuple (EVar "nsCtor") (EVar "c") (EVar "key"))) (EVar "None")))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "rowOf")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ctorsIn") (EVar "ctx"))) (EVar "named"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "forEachUnit" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forEachUnit" ((PList) PWild) (ELit LUnit))
(DFunDef false "forEachUnit" ((PCons (PVar "x") (PVar "xs")) (PVar "f")) (EBlock (DoExpr (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "forEachUnit") (EVar "xs")) (EVar "f")))))
(DTypeSig false "importOneRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importOneRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "namespaces")))
(DTypeSig false "importPlainRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importPlainRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "plainNamespaces")))
(DTypeSig false "importNsRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))))
(DFunDef false "importNsRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l") (PVar "ns")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "ns")) (EVar "o")) (arm (PCon "Some" (PVar "originKey")) () (EListLit (ETuple (EVar "ns") (EVar "l") (EVar "originKey")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "bindImported" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "bindImported" ((PVar "sc") (PVar "ns") (PVar "l") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (arm (PCon "Some" (PVar "prior")) ((GBool (EBinOp "/=" (EVar "prior") (EVar "originKey")))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")) (EBinOp "::" (EVar "prior") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (EVar "originKey"))) (DoExpr (EIf (EFieldAccess (EVar "sc") "impTrack") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "ns")) (EVar "l")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "trackMethods") (EVar "sc")) (EVar "originKey")) (ELit LUnit)))) (ELit LUnit)))))
(DTypeSig false "trackMethods" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "trackMethods" ((PVar "sc") (PVar "ifaceKey")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "nsMethod")) (EVar "name")) (EVar "key")))) (EApp (EApp (EVar "methodsIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "ifaceKey"))))
(DTypeSig false "importWildRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "importWildRows" ((PVar "sc") (PVar "srcMod")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "False")) (EVar "srcMod"))) (DoLet false false (PVar "private") (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EVar "sc") "impCtx") "sibs")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "True")) (EVar "srcMod"))) (arm (PCon "ExportedView") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EFieldAccess (EVar "sc") "impCtx")) (EVar "srcMod")) (EVar "exported")) (EVar "private")))))
(DTypeSig false "walkImport" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "UsePath") (TyCon "Unit")))))
(DFunDef false "walkImport" (PWild PWild (POr (PCon "UseName" (PList)) (PCon "UseName" (PList PWild)))) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") (PVar "loc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLastL") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EApp (EApp (EVar "endToken") (EVar "nm")) (EVar "loc")))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "recordImportMember") (EVar "w")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "walkImport" (PWild PWild (PCon "UseWild" PWild)) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseAlias" PWild (PVar "alias"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "alias")))
(DTypeSig false "recordImportMember" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "Unit")))))
(DFunDef false "recordImportMember" ((PAs "w" (PCon "W" (PVar "ctx") PWild (PVar "uri") PWild PWild PWild)) (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PVar "alias") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "withUri") (EVar "uri")) (EApp (EVar "useMemberLoc") (EVar "m")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EVar "srcMod")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "/=" (EVar "alias") (EVar "name")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EVar "endToken") (EVar "alias")) (EVar "written"))) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")) (EBinOp "::" (EVar "alias") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")))))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "recordImported" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImported" ((PVar "w") (PVar "srcMod") (PVar "name") (PVar "site")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoLet false false (PVar "key") (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "name"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EApp (EVar "uriOf") (EVar "w"))) (EVar "site")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "imports")) (EVar "key")) (ETuple (EApp (EVar "uriOf") (EVar "w")) (EVar "site"))))))
(DTypeSig false "memberKey" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "memberKey" ((PCon "W" (PVar "ctx") (PVar "me") PWild PWild PWild PWild) (PVar "srcMod") (PVar "name")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "ns")) (EVar "name")))) (EVar "importMemberNamespaces")))
(DTypeSig false "importMemberNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "importMemberNamespaces" () (EListLit (EVar "nsTy") (EVar "nsVal") (EVar "nsMethod") (EVar "nsCtor") (EVar "nsEffect")))
(DTypeSig false "preludeParseRuntime" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseRuntime" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseCore" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseCore" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseMemo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "preludeParseMemo" ((PVar "mid") (PVar "src")) (EBlock (DoLet false false (PVar "slot") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EVar "preludeParseRuntime") (EVar "preludeParseCore"))) (DoExpr (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "r"))) ((GBool (EBinOp "==" (EVar "k") (EVar "src")))) (EVar "r")) (arm PWild () (EBlock (DoLet false false (PVar "r") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "r"))))) (DoExpr (EVar "r"))))))))
(DTypeSig false "seedPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "seedPrelude" ((PVar "ctx") (PVar "mid") (PVar "src")) (EMatch (EApp (EApp (EVar "preludeParseMemo") (EVar "mid")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "expSet")) (EVar "mid")) (EVar "decls")))) (DoExpr (EApp (EVar "fillPrelude") (EVar "ctx")))))))
(DTypeSig false "preludeDefEntries" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefEntries" ((PVar "expSet") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "preludeDefsOfDecl") (EVar "expSet")) (EVar "mid")) (EVar "d")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "preludeDefsOfDecl" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefsOfDecl" ((PVar "expSet") (PVar "mid") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EApp (EVar "consIf") (EApp (EVar "dataIsPub") (EVar "vis"))) (ETuple (EVar "nsTy") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "preludeVariant") (EVar "mid"))) (EVar "variants")))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EListLit (ETuple (EVar "nsTy") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (ETuple (EVar "nsCtor") (EVar "con") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "con"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (ETuple (EVar "nsTy") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EIf (EVar "pub") (EListLit (ETuple (EVar "nsEffect") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsEffect")) (EVar "n")))) (EListLit))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (ETuple (EVar "nsTy") (EVar "name") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name")))) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (ETuple (EVar "nsIface") (EVar "name") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "preludeMethod") (EVar "mid"))) (EVar "methods"))))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "valEntry" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "valEntry" ((PVar "expSet") (PVar "mid") (PVar "pub") (PVar "n")) (EIf (EBinOp "||" (EVar "pub") (EApp (EApp (EVar "memberOfRaw") (EVar "expSet")) (EVar "n"))) (EListLit (ETuple (EVar "nsVal") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n")))) (EListLit)))
(DTypeSig false "memberOfRaw" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "memberOfRaw" ((PVar "s") (PVar "k")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "s"))))
(DTypeSig false "preludeVariant" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "preludeVariant" ((PVar "mid") (PCon "Variant" (PVar "cn") PWild)) (EListLit (ETuple (EVar "nsCtor") (EVar "cn") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn")))))
(DTypeSig false "preludeMethod" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeMethod" ((PVar "mid") (PVar "m")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "ifName") (EVar "m"))) (DoExpr (ETuple (EVar "nsMethod") (EVar "n") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsMethod")) (EVar "n"))))))
(DTypeSig false "consIf" (TyFun (TyCon "Bool") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "consIf" ((PCon "False") PWild (PVar "xs")) (EVar "xs"))
(DFunDef false "consIf" ((PCon "True") (PVar "x") (PVar "xs")) (EBinOp "::" (EVar "x") (EVar "xs")))
(DTypeSig false "fillPrelude" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "fillPrelude" ((PVar "ctx")) (EApp (EApp (EDictApp "each") (EApp (EVar "bindPrelude") (EVar "ctx"))) (EVar "preludeModules")))
(DTypeSig false "bindPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "bindPrelude" ((PVar "ctx") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modExp")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EVar "rows")))))
(DTypeSig false "bindRows" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "bindRows" ((PVar "ctx") (PVar "rows")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ns") (PVar "l") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "prelude")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l"))) (EVar "key")))) (EVar "rows")))
(DTypeSig false "indexModule" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "indexModule" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "src")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")))))
(DTypeSig false "indexParsed" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyCon "Unit")))))))
(DFunDef false "indexParsed" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "Whole")) (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")) (EListLit)))
(DData Private "Depth" () ((variant "Whole" (ConPos)) (variant "Surface" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Depth")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Surface") (PCon "Surface")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "indexAs" (TyFun (TyCon "Depth") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit")))))))))
(DFunDef false "indexAs" ((PVar "depth") (PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions") (PVar "examples")) (EBlock (DoLet false false (PVar "paired") (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "ownDefs") (EApp (EApp (EApp (EApp (EApp (EVar "collectDefs") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "paired"))) (DoLet false false (PVar "useEnv") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "aliasM") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "clash") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "sc") (ERecordCreate "ImportScope" ((fa "impCtx" (EVar "ctx")) (fa "impMe" (EVar "mid")) (fa "impEnv" (EVar "useEnv")) (fa "impAlias" (EVar "aliasM")) (fa "impClash" (EVar "clash")) (fa "impTrack" (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")))))) (DoExpr (EApp (EApp (EApp (EVar "processImports") (EVar "sc")) (EVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "examples")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addOwnToEnv") (EVar "ctx")) (EVar "useEnv")) (EVar "clash")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modules")) (EVar "mid")) (EApp (EVar "useModuleIds") (EVar "decls")))) (DoLet false false (PVar "w") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "W") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "useEnv")) (EVar "aliasM")) (EVar "clash"))) (DoExpr (EIf (EBinOp "==" (EVar "depth") (EVar "Surface")) (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "paired")) (EBlock (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "paired"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkExample") (EVar "w"))) (EVar "examples"))))))))
(DTypeSig false "walkExample" (TyFun (TyCon "W") (TyFun (TyTuple (TyCon "Decl") (TyCon "DeclPos")) (TyCon "Unit"))))
(DFunDef false "walkExample" ((PVar "w") (PTuple (PVar "d") (PVar "p"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "ctxOf") (EVar "w"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p"))))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EApp (EApp (EVar "nameLocOf") (EApp (EVar "uriOf") (EVar "w"))) (EVar "p"))))))
(DTypeSig true "doctestDecls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos")))))
(DFunDef false "doctestDecls" ((PVar "sources")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "source")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "source")) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (arm (PCon "None") () (EListLit))))) (EVar "sources")))
(DTypeSig false "processModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "processModules" ((PVar "ctx") (PVar "read") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "mid") (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false PWild (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EVar "indexModule") (EVar "ctx")) (EVar "mid")) (EVar "path")) (EVar "src"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "processParsed" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Unit"))))
(DFunDef false "processParsed" (PWild (PList)) (ELit LUnit))
(DFunDef false "processParsed" ((PVar "ctx") (PCons (PTuple (PVar "mid") (PVar "path") (PVar "decls") (PVar "positions")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions"))) (DoExpr (EApp (EApp (EVar "processParsed") (EVar "ctx")) (EVar "rest")))))
(DTypeSig false "getSrc" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "getSrc" ((PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "newCtx" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyCon "Ctx")))
(DFunDef false "newCtx" ((PVar "sibs")) (ERecordCreate "Ctx" ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "originOf" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modExp" (EApp (EVar "hmNew") (ELit LUnit))) (fa "privOrigin" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modPriv" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sibs" (EVar "sibs")) (fa "tyCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tyOrigins" (EApp (EVar "hmNew") (ELit LUnit))) (fa "ifaceMethods" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "prelude" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modLabels" (EApp (EVar "hmNew") (ELit LUnit))) (fa "recordCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "opCnt" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (ELit (LString ""))))))
(DTypeSig false "ownRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Ctx"))))
(DFunDef false "ownRows" ((PVar "ctx") (PVar "mid")) (ERecordUpdate (EVar "ctx") ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (EBinOp "++" (EVar "mid") (EVar "sep"))))))
(DTypeSig false "emptyIndex" (TyFun (TyCon "Unit") (TyCon "RefIndex")))
(DFunDef false "emptyIndex" (PWild) (EApp (EVar "indexOf") (EApp (EVar "newCtx") (EListLit))))
(DTypeSig false "indexOf" (TyFun (TyCon "Ctx") (TyCon "RefIndex")))
(DFunDef false "indexOf" ((PVar "ctx")) (ERecordCreate "RefIndex" ((fa "defs" (EFieldAccess (EVar "ctx") "defs")) (fa "refs" (EFieldAccess (EVar "ctx") "refs")) (fa "occ" (EFieldAccess (EVar "ctx") "occ")) (fa "looseIn" (EFieldAccess (EVar "ctx") "looseIn")) (fa "declared" (EUnOp "!" (EFieldAccess (EVar "ctx") "declared"))) (fa "impls" (EUnOp "!" (EFieldAccess (EVar "ctx") "impls"))) (fa "imports" (EFieldAccess (EVar "ctx") "imports")) (fa "modules" (EFieldAccess (EVar "ctx") "modules")) (fa "aliases" (EFieldAccess (EVar "ctx") "aliases")) (fa "renames" (EFieldAccess (EVar "ctx") "renames")) (fa "spans" (EFieldAccess (EVar "ctx") "spans")) (fa "ops" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt"))))))
(DTypeSig true "buildRefIndex" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndex" ((PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "parseCache") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCached") (EVar "parseCache")) (EVar "read")) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EApp (EVar "emptyIndex") (ELit LUnit))) (arm (PCon "Ok" (PVar "mods")) () (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "processModules") (EVar "ctx")) (EVar "read")) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))))))
(DTypeSig true "buildRefIndexDisk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexDisk" ((PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndex") (EVar "noOverride")) (EVar "entry")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DTypeSig false "noOverride" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "noOverride" (PWild) (EVar "None"))
(DTypeSig false "enumerateMdkFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "enumerateMdkFiles" ((PVar "root")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "enumerateWithin") (ELit (LInt 1000000000))) (ELam (PWild) (EVar "False"))) (EVar "root"))))
(DTypeSig true "enumerateWithin" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "enumerateWithin" ((PVar "limit") (PVar "closed") (PVar "root")) (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "left") (EApp (EVar "Ref") (EVar "limit"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "root"))) (DoExpr (ETuple (EApp (EVar "sort") (EUnOp "!" (EVar "acc"))) (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0)))))))
(DTypeSig false "enumerateDir" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "enumerateDir" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EApp (EVar "enumerateEntries") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EApp (EVar "sort") (EApp (EVar "dropDotEntries") (EVar "entries")))))))
(DTypeSig false "enumerateEntries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateEntries" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "left")) (EBinOp "-" (EUnOp "!" (EVar "left")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "enumerateOne") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EVar "name"))) (DoExpr (EApp (EVar "go") (EVar "rest")))) (ELit LUnit))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "enumerateOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateOne" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EIf (EApp (EVar "not") (EApp (EVar "closed") (EVar "full"))) (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "full")) (ELit LUnit))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (EVar "full") (EUnOp "!" (EVar "acc")))) (ELit LUnit)))))))
(DTypeSig false "dropDotEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropDotEntries" ((PList)) (EListLit))
(DFunDef false "dropDotEntries" ((PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "n")) (EApp (EVar "dropDotEntries") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "n") (EApp (EVar "dropDotEntries") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "midPathsOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "midPathsOf" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EApp (EApp (EApp (EVar "canonicalPathId") (EListLit)) (EListLit (EVar "root"))) (EVar "path")) (EVar "path")))) (EApp (EVar "enumerateMdkFiles") (EVar "root"))))
(DTypeSig false "directImportIds" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "directImportIds" ((PList)) (EListLit))
(DFunDef false "directImportIds" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "m") (ELit (LString "core"))) (EApp (EVar "directImportIds") (EVar "rest")) (EBinOp "::" (EVar "m") (EApp (EVar "directImportIds") (EVar "rest")))))))
(DFunDef false "directImportIds" ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "directImportIds") (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "directImportIds" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImportIds") (EVar "rest")))
(DTypeSig false "registerMidPaths" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "registerMidPaths" ((PVar "ctx") (PVar "byMid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "mid") (PVar "path")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (EVar "path"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "midsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "midsOf" ((PList)) (EListLit))
(DFunDef false "midsOf" ((PCons (PTuple (PVar "mid") PWild) (PVar "rest"))) (EBinOp "::" (EVar "mid") (EApp (EVar "midsOf") (EVar "rest"))))
(DTypeSig false "topoVisitAll" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisitAll" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "mid") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisit") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EVar "mid"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "topoVisit" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisit" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "parse") (EVar "path")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EApp (EVar "directImportIds") (EVar "decls")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "decls") (EVar "positions")) (EUnOp "!" (EVar "acc")))))))))))))))))
(DTypeSig false "topoOrderModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))))))
(DFunDef false "topoOrderModules" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EBinOp "++" (EVar "first") (EApp (EVar "midsOf") (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverseList") (EUnOp "!" (EVar "acc"))))))
(DTypeSig true "buildRefIndexProject" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexProject" ((PVar "read") (PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndexOver") (ELam ((PVar "_path") (PVar "src")) (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (EVar "projectRoot")) (EApp (EApp (EVar "projectSources") (EVar "read")) (EVar "projectRoot"))) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DData Abstract "ProjectSource" () ((variant "ProjectSource" (ConNamed (field "psModule" (TyCon "String")) (field "psPath" (TyCon "String")) (field "psText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ProjectSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ProjectSource" ((rf "psModule" (PVar "$der$a0")) (rf "psPath" (PVar "$der$a1")) (rf "psText" (PVar "$der$a2"))) false) (PRec "ProjectSource" ((rf "psModule" (PVar "$der$b0")) (rf "psPath" (PVar "$der$b1")) (rf "psText" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DTypeSig true "projectSources" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ProjectSource"))))))
(DFunDef false "projectSources" ((PVar "read") (PVar "projectRoot")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ERecordCreate "ProjectSource" ((fa "psModule" (EVar "mid")) (fa "psPath" (EVar "path")) (fa "psText" (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path"))))))) (EApp (EVar "midPathsOf") (EVar "projectRoot"))))
(DTypeSig true "buildRefIndexOver" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ProjectSource")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndexOver" ((PVar "parse") (PVar "projectRoot") (PVar "sources") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "midPaths") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "psModule") (EFieldAccess (EVar "s") "psPath")))) (EVar "sources"))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "source")) (EMatch (EFieldAccess (EVar "source") "psText") (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "source") "psPath")) (EVar "text")) (EVar "texts"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "sources"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")))) (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EListLit (EVar "projectRoot"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ETuple (EVar "mid") (EVar "path") (EListLit)))) (EVar "midPaths"))))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EVar "topoOrderModules") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EListLit)) (EVar "midPaths"))) (DoExpr (EApp (EApp (EVar "processParsed") (EVar "ctx")) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))
(DData Public "SymbolSources" () ((variant "SymbolSources" (ConNamed (field "siRead" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "siParse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))) (field "siExamples" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))))) (field "siWalked" (TyFun (TyCon "Bool") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Unit"))))) (field "siRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "siProject" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siLibrary" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siHeld" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Held"))))) (field "siKeep" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Unit")))) (field "siReused" (TyFun (TyCon "String") (TyCon "Unit")))))) ())
(DData Public "Indexed" () ((variant "Indexed" (ConNamed (field "ixImports" (TyApp (TyCon "List") (TyCon "String"))) (field "ixScope" (TyApp (TyCon "List") (TyCon "ScopeWrite"))) (field "ixReads" (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))))) ())
(DTypeSig false "distinctReads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))) (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer")))))
(DFunDef false "distinctReads" ((PVar "reads")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "read") (PVar "answer"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "questionId") (EVar "read"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EVar "kept")))))) (ELit LUnit)))))) (EVar "reads"))) (DoExpr (EUnOp "!" (EVar "kept")))))
(DTypeSig false "questionId" (TyFun (TyCon "ScopeRead") (TyCon "String")))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "False") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "True") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "h")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "False") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "True") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadLabels" (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "l")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadTypes" (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "t")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadCtors" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMethods" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadRecord" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "r")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "hdText" (TyCon "String")) (field "hdKey" (TyCon "String")) (field "hdIndexed" (TyCon "Indexed"))))) ())
(DData Private "Plan" () ((variant "Plan" (ConNamed (field "plSources" (TyCon "SymbolSources")) (field "plTexts" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "plParses" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))) ())
(DTypeSig false "textDigest" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "textDigest" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plTexts")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EMatch (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "hashStringHex") (EVar "src"))) (arm (PCon "None") () (ELit (LString "?"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "digest")) (EFieldAccess (EVar "plan") "plTexts"))) (DoExpr (EVar "digest"))))))
(DTypeSig false "parseOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "parseOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plParses")) (arm (PCon "Some" (PVar "parsed")) () (EVar "parsed")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path"))) (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siParse") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "parsed")) (EFieldAccess (EVar "plan") "plParses"))) (DoExpr (EVar "parsed"))))))
(DTypeSig false "importsOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importsOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "==" (EFieldAccess (EVar "held") "hdText") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))))) (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixImports"))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "directImportIds") (EVar "decls")))) (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path"))))))
(DTypeSig false "orderModules" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "orderModules" ((PVar "ctx") (PVar "plan") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EBinOp "++" (EVar "first") (EApp (EVar "midsOf") (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverseList") (EUnOp "!" (EVar "acc"))))))
(DTypeSig false "orderVisit" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "orderVisit" ((PVar "ctx") (PVar "plan") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "importsOf") (EVar "plan")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "imports")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EVar "imports"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "imports")) (EUnOp "!" (EVar "acc")))))))))))))))
(DTypeSig true "buildSymbolIndex" (TyFun (TyCon "SymbolSources") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildSymbolIndex" ((PVar "srcs")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EFieldAccess (EVar "srcs") "siRoots")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ETuple (EVar "mid") (EVar "path") (EListLit)))) (EFieldAccess (EVar "srcs") "siProject"))))) (DoLet false false (PVar "library") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "library")) (EVar "mid")) (ELit LUnit)))) (EFieldAccess (EVar "srcs") "siLibrary"))) (DoLet false false (PVar "plan") (ERecordCreate "Plan" ((fa "plSources" (EVar "srcs")) (fa "plTexts" (EApp (EVar "hmNew") (ELit LUnit))) (fa "plParses" (EApp (EVar "hmNew") (ELit LUnit)))))) (DoLet false false (PVar "roles") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "pair")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSubject")) (ELit (LString "subject")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSibling")) (EBinOp "++" (EBinOp "++" (ELit (LString "sibling of ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pair") "spSubject"))) (ELit (LString "")))))))) (EFieldAccess (EVar "ctx") "sibs"))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EVar "orderModules") (EVar "ctx")) (EVar "plan")) (EListLit (ELit (LString "runtime")) (ELit (LString "core")))) (EBinOp "++" (EFieldAccess (EVar "srcs") "siLibrary") (EFieldAccess (EVar "srcs") "siProject")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "seedScope") (EVar "ctx")) (EVar "plan")) (EVar "mods"))) (EVar "preludeModules"))) (DoLet false false (PVar "prelude") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preludeDigest") (EVar "plan")) (EVar "mods"))) (EVar "preludeModules")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "indexFile") (EVar "ctx")) (EVar "plan")) (EVar "library")) (EVar "roles")) (EVar "prelude"))) (EVar "mods")))))
(DTypeSig false "preludeModules" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "preludeModules" () (EListLit (ELit (LString "core")) (ELit (LString "runtime"))))
(DTypeSig false "pathOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOf" ((PVar "mods") (PVar "wanted")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EVar "path"))) (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "mid") PWild PWild)) (EBinOp "==" (EVar "mid") (EVar "wanted")))) (EVar "mods"))))
(DTypeSig false "preludeDigest" (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "preludeDigest" ((PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (arm (PCon "None") () (ELit (LString "-")))))
(DTypeSig false "seedScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "seedScope" ((PVar "ctx") (PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted"))) (EApp (EVar "parseOf") (EVar "plan"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "inScope") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "wanted")) (EVar "decls"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "noteValue") (EVar "ctx")) (EVar "inScope"))) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "inScope")) (EVar "wanted")) (EVar "decls"))))))))
(DTypeSig false "noteValue" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteValue" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "name")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "indexFile" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "indexFile" ((PVar "ctx") (PVar "plan") (PVar "library") (PVar "roles") (PVar "prelude") (PTuple (PVar "mid") (PVar "path") (PVar "imports"))) (EBlock (DoLet false false (PVar "srcs") (EFieldAccess (EVar "plan") "plSources")) (DoLet false false (PVar "text") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (DoLet false false (PVar "depth") (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "library")) (EVar "mid"))) (EVar "Surface") (EVar "Whole"))) (DoLet false false (PVar "shape") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (ELit (LString "whole")) (ELit (LString "surface")))) (DoLet false false (PVar "role") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "roles")) (EVar "mid")))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "prelude"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString "")))) (DoLet false false (PVar "isPrelude") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EVar "preludeModules"))) (DoLet false true (PVar "fresh") (ELam ((PTuple (PVar "decls") (PVar "positions"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "ownRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "examples") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (EApp (EFieldAccess (EVar "srcs") "siExamples") (EVar "path")) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "depth")) (EVar "own")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions")) (EVar "examples"))) (DoExpr (EIf (EVar "isPrelude") (EApp (EVar "fillPrelude") (EVar "ctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EFieldAccess (EVar "srcs") "siWalked") (EBinOp "==" (EVar "depth") (EVar "Whole"))) (EApp (EVar "indexOf") (EVar "own"))) (EVar "path"))) (DoLet false false (PVar "made") (ERecordCreate "Indexed" ((fa "ixImports" (EVar "imports")) (fa "ixScope" (EApp (EVar "reverseList") (EUnOp "!" (EFieldAccess (EVar "own") "scopeLog")))) (fa "ixReads" (EApp (EVar "distinctReads") (EUnOp "!" (EFieldAccess (EVar "own") "scopeReads"))))))) (DoExpr (EApp (EApp (EFieldAccess (EVar "srcs") "siKeep") (EVar "path")) (ERecordCreate "Held" ((fa "hdText" (EVar "text")) (fa "hdKey" (EVar "key")) (fa "hdIndexed" (EVar "made"))))))))) (DoLet false true (PVar "answered") (ELam ((PTuple (PVar "read") (PVar "was"))) (EBinOp "==" (EApp (EApp (EVar "answerNow") (EVar "ctx")) (EVar "read")) (EVar "was")))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "srcs") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "held") "hdKey") (EVar "key")) (EApp (EVar "not") (EVar "isPrelude"))) (EApp (EApp (EDictApp "all") (EVar "answered")) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixReads"))))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "applyScope") (EVar "ctx"))) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixScope"))) (DoExpr (EApp (EFieldAccess (EVar "srcs") "siReused") (EVar "path"))))) (arm PWild () (EApp (EApp (EDictApp "each") (EVar "fresh")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path")))))))))
(DTypeSig true "buildRefIndexProjectDisk" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))
(DFunDef false "buildRefIndexProjectDisk" ((PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EVar "buildRefIndexProject") (EVar "noOverride")) (EVar "projectRoot")) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DTypeSig true "defsOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "defsOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "defs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverseList") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "usesOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "usesOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "refs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverseList") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "binderAt" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "binderAt" ((PVar "idx") (PVar "uri") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EVar "uri")) (EFieldAccess (EVar "idx") "occ"))) (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "scanOcc") (EVar "line")) (EVar "col")) (EUnOp "!" (EVar "r"))))))
(DTypeSig false "scanOcc" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "scanOcc" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "loc") (PVar "key")) (PVar "rest"))) (EIf (EApp (EApp (EApp (EVar "locContains") (EVar "loc")) (EVar "line")) (EVar "col")) (EApp (EVar "Some") (EVar "key")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "locContains" (TyFun (TyCon "Loc") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "locContains" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (PVar "line") (PVar "col")) (EIf (EBinOp "<" (EVar "line") (EVar "sl")) (EVar "False") (EIf (EBinOp ">" (EVar "line") (EVar "el")) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "sl")) (EBinOp "<" (EVar "col") (EVar "sc"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "el")) (EBinOp ">" (EVar "col") (EVar "ec"))) (EVar "False") (EIf (EVar "otherwise") (EVar "True") (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig true "riOps" (TyFun (TyCon "RefIndex") (TyCon "Int")))
(DFunDef false "riOps" ((PVar "idx")) (EFieldAccess (EVar "idx") "ops"))
(DTypeSig true "allDefKeys" (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allDefKeys" ((PVar "idx")) (EApp (EVar "hmKeys") (EFieldAccess (EVar "idx") "defs")))
(DTypeSig true "usesCount" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "usesCount" ((PVar "idx") (PVar "key")) (EApp (EVar "listLength") (EApp (EApp (EVar "usesOf") (EVar "idx")) (EVar "key"))))
(DTypeSig true "occCountFor" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "occCountFor" ((PVar "idx") (PVar "uri")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "uri")) (EFieldAccess (EVar "idx") "occ")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "listLength") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig false "reverseList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseList" ((PVar "xs")) (EApp (EApp (EVar "reverseGo") (EVar "xs")) (EListLit)))
(DTypeSig false "reverseGo" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseGo" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "reverseGo") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "listLength" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listLength" ((PVar "xs")) (EApp (EApp (EVar "lengthGo") (EVar "xs")) (ELit (LInt 0))))
(DTypeSig false "lengthGo" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lengthGo" ((PList) (PVar "n")) (EVar "n"))
(DFunDef false "lengthGo" ((PCons PWild (PVar "xs")) (PVar "n")) (EApp (EApp (EVar "lengthGo") (EVar "xs")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))
(DTypeSig false "joinDotL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDotL" ((PList)) (ELit (LString "")))
(DFunDef false "joinDotL" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinDotL" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "joinDotL") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "splitLastL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "splitLastL" ((PList)) (EVar "None"))
(DFunDef false "splitLastL" ((PList (PVar "x"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "x"))))
(DFunDef false "splitLastL" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "pre") (PVar "last"))) (ETuple (EBinOp "::" (EVar "x") (EVar "pre")) (EVar "last")))) (EApp (EVar "splitLastL") (EVar "rest"))))
