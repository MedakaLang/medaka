# META
source_lines=1631
stages=DESUGAR,MARK
# SOURCE
-- Identity + registry substrate — Stage A-2 unit A-2.0
-- (#1111 / TYPECHECK-TARGET-ARCHITECTURE.md §2 K, §6 A-2).
--
-- ⚠️ WHAT THIS UNIT DRAINS: NOTHING, YET. It is the substrate the LATER A-2
-- units re-key their tables onto; a defect is drained by the unit that
-- converts the table it lives in, never by this one. The eight tracked
-- defects Stage A-2 as a whole addresses, read off the tracker 2026-08-03:
-- S0 #1047, #1069, #1092, #1256; S1 #1257, #1258, #1259; S2 #1090.
-- ⚠️ #1047 is already CLOSED, and NOT by this substrate — PR #1264 (unit
-- A-2.9) closed it by giving the Core IR's untagged-default registry an
-- interface identity (`ifaceIdentity`/`ifaceIdMatches`, `frontend/ast.mdk`),
-- a backend-side fix that does not use this module at all. It is listed
-- because it is one of the eight collisions that motivated the arc, not
-- because anything here drains it.
--
-- WHAT THIS UNIT LANDS: the `Ident`/`Ns` identity carrier (in
-- `frontend/ast.mdk`) and the `Registry`/`MultiRegistry`/`SetRegistry`
-- combinators (here), so each later A-2 unit has something to re-key ONE
-- table's writer + ALL its readers onto, in a single PR. Importers today:
-- `compiler/types/typecheck.mdk`, in two selective blocks totalling 29
-- names, and the sibling `compiler/types/registry_test.mdk`. Each conversion
-- stays its own reviewable, bisectable PR — §6 A-2 in the design doc.
--
-- MOST OF THIS API STILL HAS NO CALLER. `typecheck.mdk` reaches the key
-- mints plus `Registry`/`MultiRegistry`/`SetRegistry`; the rest is exercised
-- only by this file's doctests and by `compiler/types/registry_test.mdk`, so
-- a defect in it has little else to catch it. The API is therefore sized
-- against the ACTUAL target tables (enumerated in
-- `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §11.1): it carries a
-- composite-key form because five target tables have composite keys, and
-- deletion/enumeration because two conversions cannot be written without them.
--
-- `types.registry` is on every driver's import closure through
-- `compiler/types/typecheck.mdk`, but its DOCTESTS are not — `medaka test`
-- visits only the files it is given — which is why `Makefile`'s `test:`
-- target names this file and its sibling explicitly. Full incident:
-- `[W-MODULE-BLIND]`, `.claude/dossier/workflow.md` and `AGENTS.md`.
--
-- ── Why one `Ident` type generalizes a pattern already in the tree ─────────
-- The cross-module function-constraints table is already keyed
-- by `(module, name)` because its bare-name twin
-- collides across modules that declare the
-- same function name. `Ident` generalizes that pair to
-- `(namespace, origin, name)` so the ~15 `universe*`/method/record/kind
-- tables named in #1070 can all re-key onto ONE identity type — one
-- comparator, one collision-free key renderer, one place a namespace can be
-- forgotten — instead of each growing its own ad hoc qualified-pair variant.
-- The namespace argument, its measured witness, and the citation correction
-- for `resolve.mdk`'s 2-namespace precedent all live on `Ns` in
-- `frontend/ast.mdk`; they are not repeated here.
--
-- ── Placement (measured 2026-08-03; re-derive, do not trust the numbers) ───
-- `Ns`/`IdentOrigin`/`Ident` are NOT here — they live in `frontend/ast.mdk`
-- beside the `TyConOrigin` they are derived from, because they are plain data
-- and the combinators below are not (they need `support/ordmap.mdk`). The
-- gate arithmetic behind keeping the combinators OUT of `compiler/support/`:
--   PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE=<file naming ONE path> sh test/preflight.sh
-- gives 103 gates for `compiler/support/util.mdk` (`test/preflight.sh`'s
-- mark-full blast-radius arm — the whole-suite run `AGENTS.md` forbids as
-- the everyday loop) versus 25 for `compiler/types/registry.mdk`, and that 25
-- is the BYTE-IDENTICAL set `compiler/types/typecheck.mdk` selects, so this
-- module costs a later A-2 unit nothing at all. For reference `ast.mdk`
-- selects 16 — NARROWER than this file, not wider.
--
-- ── Backing store ───────────────────────────────────────────────────────────
-- Stdlib `Map` (`map.mdk`), keyed by the `RegKey` itself under its derived
-- `Ord`, so a lookup or insert compares structurally and builds no string. (It
-- was an `OrdMap` keyed by `regKeyRender`'s output, which allocated a fresh
-- string per operation.) `map` is already in the binary through
-- `support/ordmap.mdk`, which `types/typecheck.mdk` imports, so this adds no new
-- retained instance surface.
--
-- ── `identKey`: the ONE renderer, collision-free by construction ───────────
-- Every component (namespace tag, origin tag, origin module-or-empty, name)
-- is rendered through `lenKey` (`support/util.mdk`) — a length-prefixed
-- ("netstring") encoding: `lenKey s = "\{intToString (stringLength s)}:\{s}"`.
-- This is the SAME collision-free composite-key technique
-- `support/util.mdk`'s own callers already rely on (see its `lenKey`
-- doc-comment). Concatenating length-prefixed fields cannot let one field's
-- content bleed into the next boundary REGARDLESS of what characters the
-- fields contain — no separator character to reserve, so there is no
-- "adversarial name contains the separator" case to guard against (the
-- doctests below instead demonstrate the sharper adversarial case: two
-- DIFFERENT `(origin module, name)` pairs that share a character at their
-- boundary, e.g. `("ab", "c")` vs. `("a", "bc")`, which a naive `++`
-- concatenation WOULD collide on and `lenKey`-prefixing does not).
--
-- Each `identKey` is a group of EXACTLY FOUR netstrings, and a netstring
-- stream is uniquely decodable (the length prefix is all digits, so the
-- first `:` is always the delimiter). Both facts are load-bearing for the
-- composite keys below.
--
-- `identKey`'s output is OPAQUE TO CONSUMERS: no code outside this module may
-- parse it back, and this module's own non-test code does not either.
-- `regEntries` therefore does not reconstruct an `Ident` from the rendered
-- key — it keeps the original `RegKey` alongside its value in the backing map
-- instead, so recovering identities never depends on the key being decodable.
--
-- ⚠️ THIS MODULE'S TESTS ARE A STATED EXCEPTION, AND DELETING THEM WOULD BE A
-- REGRESSION, NOT A CLEANUP. Several assertions in
-- `compiler/types/registry_test.mdk` read the key's BYTES on purpose (`identKey
-- identTypeFooM == "4:type6:module1:m3:Foo"` and the three `startsWith "1:…"`
-- count-prefix lines). They are not consumers violating the contract; they are
-- the only witnesses to two invariants that no property-level test can see —
-- that the origin TAG is present, and that the ident-COUNT prefix is present.
-- Both are documented below as defense in depth precisely because the module
-- still behaves correctly without them TODAY, so a reviewer who reads only
-- this paragraph, concludes the byte-reading tests violate the contract, and
-- deletes them removes the one thing keeping injectivity independent of
-- `nsTag`'s alphabet. The contract is: opaque to CONSUMERS, transparent to the
-- tests that pin the encoding.
--
-- ── Where the tests are ────────────────────────────────────────────────────
-- The doctests kept in this file ILLUSTRATE a return value to a reader. The
-- boolean assertions about the same machinery — the ones standing in for unit
-- tests — live in the sibling `compiler/types/registry_test.mdk`, which reads
-- the doctest fixtures below through its view of this module, so no fixture
-- reaches the public surface. Three of those boolean
-- assertions could not move: the ones naming `OriginUnresolved`, because
-- `test/typecheck_compiler_source.sh`'s #1110 producer ratchet pins the set of
-- tracked files carrying a live mention of that sentinel.
--
-- ── What the target tables need: COMPOSITE keys (`RegKey`) — see
-- `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §11 for the RegKey design
-- record: the five target tables and their composite-key shapes (§11.1),
-- `regInsert`'s LAST-WRITE-WINS conflict handling (§11.2), and why a
-- re-keying conversion is not automatically behavior-preserving (§11.3).
--
-- ⚠️ `IdentOrigin` is imported WITHOUT `(..)` — its constructors are private
-- to `frontend/ast.mdk` so that `IdentModule ""` is unrepresentable (see the
-- type's doc-comment there).  `identOriginFold` is the eliminator, and
-- `mkIdent`/`identOriginBuiltin` are the only mints.
import frontend.ast.{
  Ns(..),
  Ident(..),
  IdentOrigin,
  TyConOrigin(..),
  identOriginOf,
  identOriginFold,
  identOriginBuiltin,
  mkIdent,
  -- RE-HOMED to `frontend/ast.mdk` (oracle-identity family leaf L1): the
  -- constructor oracle in `frontend/exhaust.mdk` keys on `TabKey`, and
  -- `frontend` may not import `types`.  The RENDERER (`tabKeyRender`, below)
  -- stays here — it reaches `support/util.lenKey`, which imports
  -- `support/ordmap`, and `frontend/ast.mdk` has zero imports.
  TabKey(..),
  tabKeyOf,
  tabKeyName,
  tabKeyEq,
  lookupTab,
}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omLookup,
}
import support.util.{lenKey, lenKey4, listLen, joinWith, filterList, contains}
import types.route_key.{typeTagOf}
import list.{sortBy}
import map.{Map, entries, get, insert, delete, mapWithKey, values}

-- ── identKey ─────────────────────────────────────────────────────────────

nsTag : Ns -> String
nsTag NsType = "type"
nsTag NsIface = "iface"
nsTag NsMethod = "method"
nsTag NsCtor = "ctor"
nsTag NsField = "field"
nsTag NsValue = "value"
nsTag NsEffect = "effect"

-- ⚠️ `IdentOrigin` has no "unresolved" inhabitant and no empty-module
-- inhabitant BY CONSTRUCTION (see its doc-comment in `frontend/ast.mdk`),
-- which is what stops this renderer from mapping a whole population onto one
-- constant key. Both arms below name a real origin, and `identOriginFold` is
-- total, so neither can be forgotten.
originTag : IdentOrigin -> String
originTag origin = identOriginFold "builtin" (_ => "module") origin

-- The `""` here is NOT the forbidden empty module id — it is the builtin
-- arm's contribution to a FIXED-WIDTH four-netstring group, and `lenKey ""` =
-- `"0:"` is a real netstring. No `IdentOrigin` can carry `""` as a module id,
-- so `originModuleOf` returning `""` identifies the builtin arm unambiguously.
originModuleOf : IdentOrigin -> String
originModuleOf origin = identOriginFold "" (m => m) origin

-- The one renderer — see the module doc-comment above for the collision
-- argument. Treat the result as OPAQUE. EXACTLY FOUR netstrings, always.
export
identKey : Ident -> String
identKey (Ident ns origin name) =
  lenKey4 (nsTag ns) (originTag origin) (originModuleOf origin) name

-- The `TabKey` renderer — `TkIdent` is `identKey` verbatim, so an
-- identity-bearing key renders exactly as it did before A-2.4 widened
-- `RegKey`'s identity block. The `TkBare` arm is the OTHER half of `tabKeyEq`'s
-- "never equate a
-- `TkIdent` with a `TkBare`" rule, expressed in the rendering rather than in a
-- comparator. The rendered text is what the rendering-layer tests pin.
--
-- ⚠️ ALSO EXACTLY FOUR NETSTRINGS, and the middle slot is `"bare"`, which
-- `originTag` can never produce (`identOriginFold "builtin" (_ => "module")`
-- is total and its two results are the only strings that arm can yield). So:
--   * `regKeyRender`'s injectivity argument survives verbatim — every element
--     is still a fixed group of four netstrings, so the leading key-COUNT
--     prefix still separates the identity block from the ordinal block with
--     no assumption about any tag or name spelling; and
--   * no `TkBare` render can EQUAL a `TkIdent` render, because they differ in
--     the second netstring for every possible `ns`/`name`. A bare-keyed row
--     and an identity-keyed row of the same spelling are therefore distinct
--     `OrdMap` entries — the structural exclusion A-2.3 wrote into `tabKeyEq`,
--     re-derived here for the rendered path.
-- The empty third netstring is the same fixed-width filler `identKey`'s
-- builtin arm uses (`lenKey "" = "0:"` is a real netstring); it is not a
-- module id, forbidden or otherwise.
tabKeyRender : TabKey -> String
tabKeyRender (TkIdent ident) = identKey ident
tabKeyRender (TkBare ns name) = lenKey4 (nsTag ns) "bare" "" name

-- A tuple of keys, rendered by plain concatenation, and the one `regKeyRender`
-- calls.  Injective on its own: each element contributes exactly four
-- netstrings, on BOTH `TabKey` arms, so a stream of `4n` netstrings decodes to
-- exactly one list.
export
tabKeys : List TabKey -> String
tabKeys keys = joinWith "" (map tabKeyRender keys)

ordKey : Int -> String
ordKey n = lenKey "\{n}"

-- ── RegKey: what a registry is keyed BY ───────────────────────────────────
-- Identity components first, then ORDINAL components (a parameter slot, an
-- arity index) — things that are genuinely not declarations and so have no
-- namespace and no origin. See `compiler/TYPECHECK-TARGET-ARCHITECTURE.md`
-- §11.1 for the five tables that need this and for why an ordinal is not
-- smuggled into an `Ident`'s name field.
--
-- 🚨 A-2.4 WIDENED THE IDENTITY BLOCK FROM `List Ident` TO `List TabKey`, and
-- the reason is a composition gap between two earlier units rather than a
-- preference. A-2.0 sized this type against the five composite-key target
-- tables and used `Ident`, which has no identity-less inhabitant BY DESIGN
-- (`IdentOrigin`, `frontend/ast.mdk` — that is I6.3's "the absent case must be
-- unrepresentable"). A-2.3 then established, for the tables it converted, that
-- a real conversion ALSO needs the identity-LESS half — `TkBare` — because on
-- the flat/single-file driver path every USER declaration carries
-- `OriginUnresolved` until #1115 (E-1), and a table read on BOTH driver paths
-- must be able to key both populations. It landed that as `TabKey`, on the
-- assoc-list side only; `RegKey` never composed with it.
--
-- TWO UNITS NEEDED IT, AND BOTH MOTIVATING TABLES ARE NAMED ON PURPOSE — the
-- widening is not one table's special case:
--
--   * The interface parameter-kinds table is the first table that needs BOTH at
--     once: it is keyed by (interface × parameter slot) — so it needs the
--     ordinal block, which only `RegKey` has — and it is read by
--     `checkGradedImplTys`, reached from `checkBodyImpl`, which is shared by
--     the Flat and Module arms — so it needs the bare half. Keying it by
--     `Ident` alone would have SILENTLY DISABLED the graded instance-head kind
--     check on the flat path (every flat user interface would fail to mint a
--     key, so nothing would be registered and nothing looked up, and
--     `checkGradedImplTys` abstains on a miss). That is the `loud → silent`
--     regression `AGENTS.md` grades as a severity INCREASE, and it is invisible
--     to every golden, because a check that stops firing moves no output that
--     any fixture asserts.
--   * A-2.2b's is every dispatch key below — the `obUniv*` accumulators (whose
--     buckets are `ImplUniverse`'s; the refs themselves were retired by #1112
--     A-3.4 PR2), `KeyBuckets`, `checkCallObligationsU`'s dedup key — each of which projects a head
--     through `headTyconTy`/`headTyconMono`, and those projections answer
--     `TkBare` on the flat path for exactly the reason A-2.3 gives. Keying them
--     by `Ident` alone is not merely lossy, it is unconstructible.
--
-- ⚠️ THE TWO UNITS LANDED SEPARATELY AND THEIR MINTS ARE A UNION, NOT A CHOICE.
-- A-2.4 (#1270) contributed `regKeyTabAt`; A-2.2b (#1274) contributed
-- `regKeyNTab` and `regKeyNTabAt`; `git`'s conflict puts all three in ONE hunk,
-- so "take either side" would have deleted a mint that has live callers. All
-- three are below. Whoever holds the next conflict in this block owes the same
-- discipline — union the mints, reconcile the prose.
--
-- The widening is answer-preserving for identity-bearing keys: `regKeyOf`,
-- `regKeyN`, `regKeyAt` and `regKeyNAt` still take `Ident`s and wrap them in
-- `TkIdent`, whose render is `identKey` unchanged.
--
-- 🚨 WHAT THE IDENTITY BLOCK MAY NOT HOLD, and it is not a style rule.
-- `HeadKey`'s `HkRigid` arm (below) is NOT a `TabKey` and must never become
-- one: `docs/spec/DICT-SEMANTICS.md` §8 I6.1 says a rigid type variable is not
-- a declaration and must not be assigned an identity, and A-2.2's whole reason
-- for splitting `HkRigid` out of `TabKey` was that folding it in would destroy
-- A-1's greppability. A dispatch key whose positions can be rigid therefore
-- carries the rigid positions OUTSIDE this type.
public export data RegKey =
  RegKey (List TabKey) (List Int)
  deriving (Eq, Ord, Debug)

-- The one-identity case — by far the most common, and the shape the
-- `Ident`-taking convenience wrappers below all go through.
regKeyOf : Ident -> RegKey
regKeyOf ident = RegKey [TkIdent ident] []

-- An identity TUPLE (`ImplUniverse`'s concrete bucket, the interface-dispatch table,
-- `checkCallObligationsU`'s dedup key).
regKeyN : List Ident -> RegKey
regKeyN idents = RegKey (map TkIdent idents) []

-- An identity plus an ordinal (the interface parameter-kinds table's `<iface>@<slot>`).
regKeyAt : Ident -> Int -> RegKey
regKeyAt ident slot = RegKey [TkIdent ident] [slot]

-- Identity tuple PLUS ordinals — the shape `checkCallObligationsU`'s dedup key
-- needs, and the reason it exists: that key's argument vector has ABSENT
-- positions (`Ident × [Option Ident]`, see `TYPECHECK-TARGET-ARCHITECTURE.md` §11.1), and
-- the only way to keep two vectors that differ in WHICH position is absent on
-- different keys is to carry the present positions' indices alongside the
-- present identities. Neither `regKeyN` (no ordinals) nor `regKeyAt` (one
-- ident, one ordinal) can express that, so the conversion would otherwise
-- have had to spell `RegKey` by hand and re-derive the injectivity argument.
regKeyNAt : List Ident -> List Int -> RegKey
regKeyNAt idents ords = RegKey (map TkIdent idents) ords

-- ── The `TabKey`-taking mints (A-2.4 + A-2.2b) ────────────────────────────
-- The four above are the `Ident`-only conveniences; these are what a
-- conversion whose site may or may not have identity calls, having minted its
-- key through `tabKeyOf` (the ONE total mint). A site that CAN prove it has
-- identity should still prefer the `Ident` forms — `regKeyOfTab (TkIdent i)`
-- and `regKeyOf i` are the same key, but the latter says so in the type.
export
regKeyOfTab : TabKey -> RegKey
regKeyOfTab key = RegKey [key] []

-- The parameter-kinds table's (interface × slot) key, in the shape that keeps
-- the slot an ORDINAL rather than text spliced into a name. This is the direct
-- replacement for the text key `"\{iface}@\{i}"`.
regKeyTabAt : TabKey -> Int -> RegKey
regKeyTabAt key slot = RegKey [key] [slot]

-- The `TabKey` peer of `regKeyN` — an identity TUPLE whose members may or may
-- not carry identity. `ImplUniverse`'s concrete bucket `(interface, receiver head)`
-- pair is the first table that needs it: its interface half is bare by derivation
-- (`Predicate` carries no origin — see `builtinClassPresent` in
-- `types/typecheck.mdk`) while its
-- head half is whatever `headTyconTy` projected, so ONE key genuinely mixes the two
-- populations.
export
regKeyNTab : List TabKey -> RegKey
regKeyNTab keys = RegKey keys []

-- The `TabKey` peer of `regKeyNAt` — an identity TUPLE plus ordinals, which is
-- what a key over a whole ARGUMENT VECTOR needs: the ordinal block carries the
-- vector's arity and the indices of the positions the identity block came
-- from, so two vectors differing only in WHICH position is absent stay apart
-- (#607). `checkCallObligationsU`'s dedup key is the first user.
export
regKeyNTabAt : List TabKey -> List Int -> RegKey
regKeyNTabAt keys ords = RegKey keys ords

export
regKeyOrdinals : RegKey -> List Int
regKeyOrdinals (RegKey _ ords) = ords

-- OPAQUE, exactly as `identKey` is. The leading key-count netstring is what
-- makes the identity block and the ordinal block unambiguously separable
-- without assuming anything about tag or name spellings.
export
regKeyRender : RegKey -> String
regKeyRender (RegKey keys ords) =
  lenKey "\{listLen keys}" ++ tabKeys keys ++ joinWith "" (map ordKey ords)

-- ── The backing table of the three registries ─────────────────────────────
-- Entries sit under the hash of their key, each with its key, so a lookup
-- compares integers on the way down the tree and compares `RegKey`s only
-- inside one bucket.  Registries are read about a hundred times for each
-- write, and a structural comparison at every node was most of a read.  Two
-- keys may share a hash; `regKeyEq` decides inside the bucket.
type Buckets a = Map Int (List (RegKey, a))

-- Never above 2^46, so the product cannot leave an `Int`.
hashStep : Int -> Int -> Int
hashStep acc x = bitAnd (acc * 31 + x) 0x3FFFFFFFFFFF

nsOrdinal : Ns -> Int
nsOrdinal NsType = 1
nsOrdinal NsIface = 2
nsOrdinal NsMethod = 3
nsOrdinal NsCtor = 4
nsOrdinal NsField = 5
nsOrdinal NsValue = 6
nsOrdinal NsEffect = 7

tabKeyHash : TabKey -> Int
tabKeyHash (TkIdent (Ident ns origin name)) =
  hashStep
    (hashStep (hashString name) (nsOrdinal ns))
    (identOriginFold 0 (mid => hashString mid) origin)
tabKeyHash (TkBare ns name) = hashStep (hashString name) (nsOrdinal ns + 8)

regKeyHash : RegKey -> Int
regKeyHash (RegKey keys ords) = ordinalsHash ords (tabKeysHash keys 0)

tabKeysHash : List TabKey -> Int -> Int
tabKeysHash [] acc = acc
tabKeysHash (k :: rest) acc = tabKeysHash rest (hashStep acc (tabKeyHash k))

ordinalsHash : List Int -> Int -> Int
ordinalsHash [] acc = acc
ordinalsHash (n :: rest) acc = ordinalsHash rest (hashStep acc (n + 1))

bucketsGet : RegKey -> Buckets a -> Option a
bucketsGet k table = do
  bucket <- get (regKeyHash k) table
  lookupReg k bucket

-- The value at [k] becomes [f] of what was there.
bucketsUpdate : RegKey -> (Option a -> a) -> Buckets a -> Buckets a
bucketsUpdate k f table =
  let h = regKeyHash k
  match get h table
    Some bucket => insert h (go bucket) table
    None => insert h [(k, f None)] table
  where
    go [] = [(k, f None)]
    go ((k2, v) :: rest)
      | regKeyEq k k2 = (k, f (Some v)) :: rest
      | otherwise = (k2, v) :: go rest

bucketsDelete : RegKey -> Buckets a -> Buckets a
bucketsDelete k table =
  let h = regKeyHash k
  match get h table
    None => table
    Some bucket => match filterList ((k2, _) => not (regKeyEq k k2)) bucket
      [] => delete h table
      kept => insert h kept table

-- Every entry, in no order a caller may rely on.
bucketsUnordered : Buckets a -> List (RegKey, a)
bucketsUnordered table = flatMap identity (values table)

-- Every entry in ascending order of `RegKey`'s derived `Ord`.
bucketsEntries : Buckets a -> List (RegKey, a)
bucketsEntries table =
  sortBy (a b => compare (fst a) (fst b)) (bucketsUnordered table)

bucketsSize : Buckets a -> Int
bucketsSize table = fold (n bucket => n + listLen bucket) 0 (values table)

-- ── Registry: a last-write-wins map from a `RegKey` to one value ──────────
-- A lookup allocates nothing.  Each value is stored beside its key, so
-- `regEntries` hands identities back out.
public export data Registry v = Registry (Buckets v)

export
regEmpty : Registry v
regEmpty = Registry Map.empty

export
regLookupK : RegKey -> Registry v -> Option v
regLookupK k (Registry m) = bucketsGet k m

export
regLookup : Ident -> Registry v -> Option v
regLookup ident r = regLookupK (regKeyOf ident) r

export
regInsertCheckedK : RegKey -> v -> Registry v -> (Registry v, Bool)
regInsertCheckedK k v (Registry m) =
  (Registry (bucketsUpdate k (_ => v) m), isSome (bucketsGet k m))

-- NOT `fst (regInsertCheckedK …)`: that form did the `has` tree walk
-- and threw the answer away. The overwrite signal costs a lookup, so the
-- caller who does not want it does not pay for it.
export
regInsertK : RegKey -> v -> Registry v -> Registry v
regInsertK k v (Registry m) = Registry (bucketsUpdate k (_ => v) m)

regInsert : Ident -> v -> Registry v -> Registry v
regInsert ident v r = regInsertK (regKeyOf ident) v r

export
regDeleteK : RegKey -> Registry v -> Registry v
regDeleteK k (Registry m) = Registry (bucketsDelete k m)

regDelete : Ident -> Registry v -> Registry v
regDelete ident r = regDeleteK (regKeyOf ident) r

-- Enumeration order is `RegKey`'s derived `Ord` order, which is
-- NEITHER declaration order NOR alphabetical by name — see "What a conversion
-- still has to review" in the module doc-comment. It IS deterministic.
regEntries : Registry v -> List (RegKey, v)
regEntries (Registry m) = bucketsEntries m

export
regSize : Registry v -> Int
regSize (Registry m) = bucketsSize m

-- The bulk-delete `rejectCyclicAliases` (`types/typecheck.mdk`) needs: it
-- enumerates the alias table, computes a cyclic set, then rebuilds the table
-- without those entries. The predicate takes the whole `(key, value)` pair
-- so it drops straight into `filterList`'s shape, matching the existing site.
export
regFilter : ((RegKey, v) -> Bool) -> Registry v -> Registry v
regFilter p (Registry m) = regFromEntries (filterList p (bucketsUnordered m))

-- Last entry wins on a duplicate key, matching `regInsert`.
export
regFromEntries : List (RegKey, v) -> Registry v
regFromEntries entries = regFromEntriesGo entries regEmpty

regFromEntriesGo : List (RegKey, v) -> Registry v -> Registry v
regFromEntriesGo [] acc = acc
regFromEntriesGo ((k, v) :: rest) acc =
  regFromEntriesGo rest (regInsertK k v acc)

-- Whole-table copy, the `ModuleCtx` ↔ `GraphCtx.crossRun` shape (`types/typecheck.mdk`
-- copies whole tables between the two in both directions). RIGHT-BIASED: an
-- entry in `newer` wins over the same key in `older`, which is what a
-- last-write-wins table's copy has always meant.
export
regMerge : Registry v -> Registry v -> Registry v
regMerge older (Registry newer) =
  regFromEntriesGo (bucketsUnordered newer) older

-- ── MultiRegistry: explicitly commutative — no entry can be lost to order ──
-- Unlike `Registry`, `mregAdd` never overwrites: every value ever added under
-- a key is kept, so which order two calls happen in cannot make one
-- registration disappear (the failure mode `Registry`'s last-write-wins
-- accepts on purpose). The internal LIST order under one key may still
-- differ by call order — the "order-free" guarantee is about completeness
-- (nothing is dropped), not about the enumeration order of `mregLookup`'s
-- result.
public export data MultiRegistry v = MultiRegistry (Buckets (List v))

export
mregEmpty : MultiRegistry v
mregEmpty = MultiRegistry Map.empty

export
mregAddK : RegKey -> v -> MultiRegistry v -> MultiRegistry v
mregAddK k v (MultiRegistry m) =
  MultiRegistry (bucketsUpdate k (held => v :: optionOr [] held) m)

mregAdd : Ident -> v -> MultiRegistry v -> MultiRegistry v
mregAdd ident v mr = mregAddK (regKeyOf ident) v mr

-- The values of [earlier], each bucket followed by the one of [later].
-- APPEND, not `mregAddK`'s prepend, and the difference is load-bearing for
-- ONE of the two buckets that needs it. Attributing it to both overstates it, so
-- name which is which.
--
-- The two buckets are `ImplUniverse`'s, a view of `ImplEnv`'s `ieConcrete`
-- and `ieHeadless`, written by `ieInsertRowAt` (`types/tc_env.mdk`).  The property
-- below holds there, not in a per-universe accumulator.
--
--   * the HEADLESS bucket (`univHeadless`) — THIS is the first-match reader.
--     `findMatchingImplReqsU` reaches it directly, on both its clauses, as
--     `firstReqMatch (univHeadless …)`, and its own doc-comment records that
--     the order is a deliberate soundness/conformance property and not an
--     order-immaterial coherence argument. A prepend here would silently
--     invert which impl's `requires` get discharged.
--   * the CONCRETE bucket (`univConcreteBucket`) — NOT read first-match, and not
--     read by `findMatchingImplReqsU` at all. That function's concrete arm goes
--     through `concreteReqMatchByIface` → `ieSelectRowByIface`, which reads
--     `bodyImplEnvRef` — a DIFFERENT table (and a DIFFERENT population: the
--     module's scoped `IE`; the order argument here is unaffected, since
--     neither table is this bucket). The concrete bucket's own
--     readers are `univConcreteBucket`'s, `implMatchesU`
--     and `oblCallVerdict`, and all are boolean EXISTENCE tests
--     (`bucketArgsMatch`/`bucketRecvMatch`, `||`-folded), for which bucket
--     order is immaterial.
--
-- `ieInsertRowAt` is the only writer into `IE`'s two interface-keyed buckets, so an
-- insert path that does not go through it owes this paragraph another re-read.
--
-- A batch, not one value: appending a value copies its bucket, so a bucket every row
-- lands in would cost the square of its rows. [later] holds the batch, each bucket in
-- forward order.
export
mregAppendAll : MultiRegistry v -> MultiRegistry v -> MultiRegistry v
mregAppendAll (MultiRegistry earlier) (MultiRegistry later)
  | isEmpty earlier = MultiRegistry later
  | otherwise =
    MultiRegistry
      (fold
        (m (k, vs) => bucketsUpdate k (held => optionOr [] held ++ vs) m)
        earlier
        (bucketsUnordered later))

export
mregLookupK : RegKey -> MultiRegistry v -> List v
mregLookupK k (MultiRegistry m) = optionOr [] (bucketsGet k m)

mregLookup : Ident -> MultiRegistry v -> List v
mregLookup ident mr = mregLookupK (regKeyOf ident) mr

-- `MultiRegistry` needs an enumeration: without one, a
-- conversion can write a table it can never walk. Same order caveat as
-- `regEntries`.
mregEntries : MultiRegistry v -> List (RegKey, List v)
mregEntries (MultiRegistry m) = bucketsEntries m

-- Number of DISTINCT keys, not the total number of values added.
mregSize : MultiRegistry v -> Int
mregSize (MultiRegistry m) = bucketsSize m

-- Bucket-CONCATENATING union: no value from either side is dropped, which is
-- the invariant that makes this type worth having. `newer`'s values for a
-- shared key are prepended, matching `mregAdd`'s own prepend.
mregMerge : MultiRegistry v -> MultiRegistry v -> MultiRegistry v
mregMerge older newer = mregMergeGo (mregEntries newer) older

mregMergeGo : List (RegKey, List v) -> MultiRegistry v -> MultiRegistry v
mregMergeGo [] acc = acc
mregMergeGo ((k, vs) :: rest) acc = mregMergeGo rest (mregAddAll k vs acc)

mregAddAll : RegKey -> List v -> MultiRegistry v -> MultiRegistry v
mregAddAll _ [] acc = acc
mregAddAll k (v :: vs) acc = mregAddAll k vs (mregAddK k v acc)

-- ── SetRegistry: membership only ──────────────────────────────────────────
-- Stores the `RegKey` as its value so the set can be ENUMERATED, which a
-- size query (`sregSize`) and any "did you mean" candidate list need.
export data SetRegistry = SetRegistry (Buckets Unit)

sregEmpty : SetRegistry
sregEmpty = SetRegistry Map.empty

sregAddK : RegKey -> SetRegistry -> SetRegistry
sregAddK k (SetRegistry m) = SetRegistry (bucketsUpdate k (_ => ()) m)

sregAdd : Ident -> SetRegistry -> SetRegistry
sregAdd ident s = sregAddK (regKeyOf ident) s

-- The number of members; a count cannot be written against this type without it.
sregSize : SetRegistry -> Int
sregSize (SetRegistry m) = bucketsSize m

sregKeys : SetRegistry -> List RegKey
sregKeys (SetRegistry m) = map fst (bucketsEntries m)

export
sregMerge : SetRegistry -> SetRegistry -> SetRegistry
sregMerge older newer = sregMergeGo (sregKeys newer) older

sregMergeGo : List RegKey -> SetRegistry -> SetRegistry
sregMergeGo [] acc = acc
sregMergeGo (k :: rest) acc = sregMergeGo rest (sregAddK k acc)

-- ── SpellingPop: declarations indexed by the spelling a reader arrives with ─
-- Three projections of one population, kept in step by the one writer
-- `spInsert`:
--   * `spRows`: every declaration registered under a spelling, as `(identity,
--     owner name, payload)`.  Upsert by identity, so a declaration registered
--     twice keeps one row, in the position of its latest registration.
--   * `spFloor`: the payload registered last under each spelling, whatever
--     its identity.  An unstamped declaration has no identity and reaches
--     only this projection.
--   * `spCollided`: the spellings holding two or more distinct identities,
--     most recent first.  Normally empty, which is what lets a reader pay
--     per collision rather than per spelling.
-- The payload type is a parameter, so the elaborated payloads stay with the
-- typechecker and this module reads none of its state.
export data SpellingPop a =
  SpellingPop (OrdMap (List (Ident, String, a))) (OrdMap a) (List String)

export
spEmpty : SpellingPop a
spEmpty = SpellingPop omEmpty omEmpty []

-- The population whose three projections are [rows], [floor] and [collided],
-- for a reader rebuilding one from projections it was written as.  It checks
-- nothing: projections that `spInsert` would not have produced stay so.
export
spFromProjections : OrdMap (List (Ident, String, a)) ->
  OrdMap a ->
  List String ->
  SpellingPop a
spFromProjections rows floor collided = SpellingPop rows floor collided

-- Registers [payload] under [spelling], owned by the declaration named
-- [owner].  `None` for the identity updates the floor alone.
export
spInsert : Option Ident ->
  String ->
  String ->
  a ->
  SpellingPop a ->
  SpellingPop a
spInsert None spelling _ payload (SpellingPop rows floor collided) =
  SpellingPop rows (omInsert spelling payload floor) collided
spInsert (Some ident) spelling owner payload (SpellingPop rows floor collided) =
  let prior = optionOr [] (omLookup spelling rows)
  let next =
    filterList (row => spRowIdent row /= ident) prior
      ++ [(ident, owner, payload)]
  let collided2 =
    if listLen next >= 2 && not (contains spelling collided) then
      spelling :: collided
    else
      collided
  SpellingPop
    (omInsert spelling next rows)
    (omInsert spelling payload floor)
    collided2

spRowIdent : (Ident, String, a) -> Ident
spRowIdent (ident, _, _) = ident

export
spRows : SpellingPop a -> OrdMap (List (Ident, String, a))
spRows (SpellingPop rows _ _) = rows

export
spFloor : SpellingPop a -> OrdMap a
spFloor (SpellingPop _ floor _) = floor

export
spCollided : SpellingPop a -> List String
spCollided (SpellingPop _ _ collided) = collided

-- The population with [f] applied to every payload, identities, owners and
-- collisions kept.  The one way to rebuild a population over another payload
-- type, since the constructor is private.
export
spMap : (a -> b) -> SpellingPop a -> SpellingPop b
spMap f (SpellingPop rows floor collided) =
  SpellingPop
    (mapWithKey (_ cands => map (row => spMapRow f row) cands) rows)
    (mapWithKey (_ payload => f payload) floor)
    collided

spMapRow : (a -> b) -> (Ident, String, a) -> (Ident, String, b)
spMapRow f (ident, owner, payload) = (ident, owner, f payload)

export
spCandsOf : String -> SpellingPop a -> List (Ident, String, a)
spCandsOf spelling pop = optionOr [] (omLookup spelling (spRows pop))

-- The payload the declaration [ident] registered under [spelling], if any.
export
spLookupIdent : Ident -> String -> SpellingPop a -> Option a
spLookupIdent ident spelling pop =
  map
    (row => match row
      (_, _, payload) => payload)
    (find (row => spRowIdent row == ident) (spCandsOf spelling pop))

-- The payload of the declaration an occurrence spelled [spelling] denotes: the
-- one its [ident] names, or the latest under the spelling for an occurrence
-- no scope resolved, which only a rejected module or a tree with no resolve
-- holds.  An identity with no row answers nothing, never the spelling's.
export
spLookup : Option Ident -> String -> SpellingPop a -> Option a
spLookup (Some ident) spelling pop = spLookupIdent ident spelling pop
spLookup None spelling pop = omLookup spelling (spFloor pop)

-- Every payload, one per declaration: a spelling's rows, or its floor when only
-- unstamped declarations have it.
export
spPayloads : SpellingPop a -> List a
spPayloads pop =
  flatMap
    ((spelling, payload) => match spCandsOf spelling pop
      [] => [payload]
      cands => map ((_, _, p) => p) cands)
    (entries (spFloor pop))

-- ── The COMPOSITE assoc-list half (A-2.4) ─────────────────────────────────
-- `lookupTab`'s peer for a table whose key carries ORDINALS as well as
-- identity, and which keeps its assoc-list representation for the two reasons
-- `TabKey`'s doc-comment above gives (allocation: comparison here builds
-- nothing, while `Registry` renders a fresh `String` per lookup; and
-- enumeration order, which an assoc list preserves by construction).
-- The interface parameter-kinds table is the first such table.
--
-- ⚠️ ORDINALS FIRST, and it is the same "least discriminating first is wrong"
-- argument `tabKeyEq` makes for names. Every entry this scans shares the
-- interface's namespace, and within one interface's block every entry shares
-- the identity too — the SLOT is the component that actually decides, so
-- comparing it first short-circuits the common non-match before touching the
-- identity at all.
regKeyEq : RegKey -> RegKey -> Bool
regKeyEq (RegKey k1 o1) (RegKey k2 o2) = intsEq o1 o2 && tabKeysEq k1 k2

intsEq : List Int -> List Int -> Bool
intsEq [] [] = True
intsEq (a :: as2) (b :: bs) = a == b && intsEq as2 bs
intsEq _ _ = False

tabKeysEq : List TabKey -> List TabKey -> Bool
tabKeysEq [] [] = True
tabKeysEq (a :: as2) (b :: bs) = tabKeyEq a b && tabKeysEq as2 bs
tabKeysEq _ _ = False

-- FIRST match wins, exactly as `lookupTab` and the `lookupAssoc` it replaces —
-- so a prepend still shadows, which is the overlay ordering
-- the registration of interface parameter kinds relies on (a module's own decls are registered as a
-- FRONT overlay over the accumulated universe).
export
lookupReg : RegKey -> List (RegKey, v) -> Option v
lookupReg _ [] = None
lookupReg k ((k2, v) :: rest) =
  if regKeyEq k k2 then Some v else lookupReg k rest
-- ── HeadKey: the result of projecting a type's HEAD TYPE CONSTRUCTOR ──────
-- Stage A-2 unit A-2.2 (#1111).  `types/typecheck.mdk`'s head projections —
-- `headTyconMono : Mono -> …` (the GOAL side of a dispatch key) and
-- `headTyconTy : Ty -> …` (the IMPL side) — both had `Option String` as their
-- result, so the identity `Mono.TCon`/`Ty.TyCon` already CARRY (Stage A-1) was
-- thrown away at the return type.  This is the type that lets it through.
--
-- 🚨 THE DECLARATION HALF IS `TabKey` ITSELF, NOT A COPY OF IT.  A-2.2 was
-- authored while A-2.3 (#1267) was still open, so its first draft minted its
-- own `HkIdent`/`HkBare` pair; that premise expired when A-2.3 landed, and two
-- near-identical ADTs — two mints, two name projections — in ONE file is a
-- seam every later unit that builds a dispatch key would have to relate at
-- every site.  So a head that IS a declaration is a `TabKey`, and `tabKeyOf`
-- above is the one place the "does this origin carry identity?" question is
-- answered.
--
-- ⚠️ THE ONE REAL DIVERGENCE, AND IT IS PAID ONCE HERE.  `TabKey` carries an
-- `Ns` (inside `TkIdent`'s `Ident`, and directly on `TkBare`) and a head
-- projection has no use for one: the head of a TYPE is always in the TYPE
-- namespace, so that field is redundant-but-always-`NsType` inside every
-- `HkDecl`.  It is fixed at the single mint below — `headKeyOfCon` supplies
-- `NsType` and nothing else may — which is why the unification was chosen over
-- a second ADT whose only difference from this one is an absent field: the
-- redundancy is one constant in one function, where a parallel key type would
-- have to be related to `TabKey` at every future dispatch-key seam.
--
-- 🚨 `None` STILL MEANS ONE THING, and it is not what `TkBare` means.  The
-- projections stay `Option HeadKey` because two absences are not the same
-- fact:
--
--   (1) "this type has no head type constructor at all" — a bare tyvar, or a
--       type whose head node is none of the arms the projection classifies
--       (e.g. `Eq a => a`, whose peeled body is itself a bare tyvar).  That
--       is what `None` meant before this unit and what it means after,
--       unchanged at every call site.  It is a property of the TYPE.
--
--       ⚠️ THIS EXAMPLE USED TO READ "a `TyConstrained`, whose peeled body is
--       itself headless" — a WRAPPER standing in for a BODY, which is precisely
--       the over-generalisation #1630 was: `Eq a => Int` peels to a `TyCon` and
--       is headed.  The body decides, never the wrapper; the example is now a
--       body that really is headless.
--
--       ⚠️ THIS LIST SAID "A FUNCTION TYPE, AN EFFECT ROW" UNTIL #1617/#1618
--       AND BOTH ENTRIES ARE NOW FALSE ON THE DISPATCH PROJECTIONS.  An arrow
--       head answers `Some (headKeyOfCon OriginBuiltin funHeadTag)` — the
--       synthetic `__fun__` bucket (`types/route_key.mdk`) — and an
--       effect-carrying head is PEELED to its inner head, so `<Stdout> Int`
--       answers `Some Int`.  A constraint wrapper is peeled the same way as of
--       #1630, so `Eq a => Int` answers `Some Int` too.  The projections that
--       moved are `headTyconTy`
--       (impl side) and `headTyconMono` (goal side).  The one that did NOT
--       move is deliberate:
--         * `headTyconNameMono` still answers `None` for an arrow and an effect
--           row: it asks for the NAME of a declared type constructor, and an
--           arrow names no declaration.  The CONSTRAINT entry does not
--           apply to it at all: it walks `Mono`, and `Mono` has no constrained
--           constructor — constraints have become obligations by then — so
--           there is no arm it could gain or decline.
--       It carries its own derivation in `types/typecheck.mdk`.  So "what `None`
--       means" is now a property of the TYPE **and** of WHICH projection you
--       asked; do not re-derive one side's answer from the other's.
--   (2) "there is a head type constructor, but no identity for it" — `mkIdent`
--       answers `None` on the FLAT/single-file driver path, where a user
--       declaration still carries the pipeline-stage marker (`Ns`' doc-comment
--       in `frontend/ast.mdk`; the flat path stays unstamped while #1115 is open).  That
--       is a property of the PIPELINE, and it is `TkBare`, inside `HkDecl`.
--
-- Collapsing (1) into (2) — dropping the `Option` — is the conflation class
-- this whole stage exists to remove.
--
-- 🚨 AND THERE IS A THIRD FACT, which is why this is not simply
-- `Option TabKey`.  `headTyconMono` has an explicit `TRigid n => Some n` arm:
-- a head fabricated from a type-PARAMETER name.  `docs/spec/DICT-SEMANTICS.md`
-- §8 I6.1 says such a head denotes a rigid type variable, is not a
-- declaration, and MUST NOT be assigned an identity — and `Mono`'s own
-- doc-comment (`types/typecheck.mdk`) records that the arm is
-- ANSWER-PRESERVING, NOT CORRECT, kept deliberately, and that A-1's gain was
-- making the violation GREPPABLE rather than invisible inside `TCon`.
--
-- Routing a rigid head into `TkBare` would throw that gain away at exactly the
-- layer A-1 bought it for: `TkBare` means "a real declaration whose module id
-- has not been acquired yet", and two `TkBare`s of the same name ARE the same
-- declaration on the flat path.  A rigid `a` is not a declaration at ALL, so
-- it must not be able to sit in the same inhabitant as one.  `HkRigid` keeps
-- the I6.1 residual visible AND greppable at the key layer, which is what lets
-- the follow-on semantics unit delete it by deleting an arm.
--
-- ⚠️ THIS UNIT CHANGES NO ANSWER.  Every consumer projects straight back to
-- the bare name, so a rigid head is still handed out as a dispatch key exactly
-- as it was.  Whoever removes that must remove the ARM, not this inhabitant.
-- lint-disable-next-line rule-clone-type
public export data HeadKey =
  -- a real head type constructor: `TkIdent` when its declaring module is known
  -- (§8 I4's `(originModule, name)`) or the LANGUAGE provides it
  -- (`IdentBuiltin`); `TkBare` when no identity has been acquired.  Always
  -- `NsType` — see the divergence note above.
  | HkDecl TabKey
  -- 🚨 NOT A DECLARATION: the parameter name of a rigid type variable, handed
  -- out as a dispatch key.  The §8 I6.1 residual, named rather than hidden.
  | HkRigid String
  deriving (Eq, Ord, Debug)

-- The ONE mint for a head that IS a declaration, and the ONE place `NsType` is
-- supplied.  Argument order mirrors `tconFrom : TyConOrigin -> String -> Mono`
-- (`types/typecheck.mdk`), the mint that BUILT the head this projects, so a
-- swapped pair does not typecheck.
--
-- There is deliberately no rigid-head key helper: `HkRigid` is applied at exactly
-- one site (`headTyconMono`'s `TRigid` arm) and a one-line helper would make
-- that site read like a routine mint rather than the flagged violation it is.
export
headKeyOfCon : TyConOrigin -> String -> HeadKey
headKeyOfCon origin name = HkDecl (tabKeyOf NsType origin name)

-- The bare name inside a head key, whatever its inhabitant.  Allocation-free:
-- it returns a `String` that already exists.
--
-- A NAME question only: no dispatch key may read it, because two modules'
-- same-named types share a name (#1397).  Dispatch keys read `headKeyTag`
-- below, and `grep -nw headKeyName compiler/types/typecheck.mdk` prints
-- nothing.
export
headKeyName : HeadKey -> String
headKeyName (HkDecl k) = tabKeyName k
headKeyName (HkRigid name) = name

-- The dispatch word of a head key (`typeTagOf`): the tag every engine files
-- an impl under and reads a value's type as, qualified by the declaring
-- module for a type the prelude does not declare (#1397).  `headKeyName` stays
-- the answer to a NAME question; a dispatch key is this.
export
headKeyTag : HeadKey -> String
headKeyTag (HkDecl (TkIdent (Ident _ origin name))) =
  identOriginFold name (m => typeTagOf (OriginModule m) name) origin
headKeyTag (HkDecl k) = tabKeyName k
headKeyTag (HkRigid name) = name

-- ── Keying a table BY a projected head — Stage A-2 unit A-2.2b (#1111) ────
-- A-2.2 widened the two head PROJECTIONS to carry identity and stopped there:
-- every consumer projected straight back to a bare name, so no table's key
-- moved. This is the layer that lets a table be keyed by the projection.
--
-- 🚨 A HEAD POSITION CARRIES ONE OF **THREE** FACTS, AND A KEY MUST KEEP ALL
-- THREE APART. `headKeyTagOr <dflt>` (`types/typecheck.mdk`) collapses them to
-- two — a name, or the placeholder — which is exactly what this replaces:
--
--   ABSENT      `None` — the type has NO head type constructor (a bare tyvar;
--               ⚠️ NOT a function type and NOT an effect row on the dispatch
--               projections since #1617/#1618 — see the (1)/(2)/(3) note above
--               `HeadKey` for which projections moved and which did not).
--               A property of the TYPE.
--   DECLARATION `Some (HkDecl tk)` — a real head. Keyable, and the key is
--               `tk`, which already distinguishes the identity-bearing
--               (`TkIdent`) from the not-yet-identified (`TkBare`) case.
--   RIGID       `Some (HkRigid n)` — a type PARAMETER name handed out as a
--               dispatch key. §8 I6.1: NOT a declaration, and MUST NOT be
--               assigned an identity or become a table key.
--
-- The result type is `Option RegKey` and its `None` is the RIGID case — "this
-- position cannot be keyed at all", which is a different fact from the
-- ABSENT input and must not be confused with it. ABSENT is keyable, and its
-- key is `RegKey [] []`: an EMPTY identity block, which no declaration can
-- ever produce (every declaration key carries at least one `TabKey`), so the
-- headless bucket is structurally disjoint from every concrete one without a
-- reserved name like `noneHeadTag` having to be un-shadowable.
--
-- ⚠️ REFUSING TO KEY A RIGID IS ANSWER-PRESERVING HERE, not a narrowing, and
-- the derivation is about the WRITER, not about this function: the only
-- writer of a head-keyed dispatch bucket is the key-entry mint via `headTyconTy`,
-- whose arms are `TyCon`/`TyTuple` — it has no `TRigid` arm and structurally
-- CANNOT emit one. So a rigid GOAL head looked up a bucket that no writer
-- could have filled, and answering "no bucket" is the same empty list the
-- bare-name lookup returned. See `headBucketKey`.
-- The DECLARATION half of a projected head, or `None` when the projection is
-- the §8 I6.1 rigid residual. The peer of `headBucketKey` for a key that is a
-- TUPLE — `ImplUniverse`'s concrete-bucket `(interface, receiver head)` pair, and
-- `checkCallObligationsU`'s argument vector — where the head is one COMPONENT
-- of the key rather than the whole of it, so a `RegKey` is the wrong return
-- type.
export
headKeyDecl : HeadKey -> Option TabKey
headKeyDecl (HkDecl key) = Some key
headKeyDecl (HkRigid _) = None

-- The IDENTITY inside a projected head, or `None` when the head has none —
-- the two-`None`-cases-collapsed peer of `headKeyDecl`, for a consumer that
-- needs the `Ident` itself rather than a `TabKey` it will only ever key with.
--
-- 🚨 THE TWO `None`s ARE DELIBERATELY COLLAPSED, AND THAT IS SAFE ONLY FOR A
-- LOOKUP.  `HkRigid` (§8 I6.1: not a declaration) and `HkDecl (TkBare …)` (a
-- declaration whose module id has not been acquired — the flat/loader-less
-- path, #1115 / E-1) are different facts, and `headKeyDecl`/`headBucketKey`
-- keep them apart because their consumers key a BUCKET, where the distinction
-- decides whether a row may be written.  This one answers "which row does this
-- head select?", where both facts have the same correct answer — *no identity,
-- therefore no row* — and merging them is exactly `tabKeyEq`'s rule that
-- absence never matches, not even itself.  A consumer that needs to tell the
-- two apart must call `headKeyDecl`; adding a `TkBare` fallback HERE would
-- resurrect the bare-name collision the identity layer exists to remove.
export
headKeyIdent : HeadKey -> Option Ident
headKeyIdent (HkDecl (TkIdent ident)) = Some ident
headKeyIdent (HkDecl (TkBare _ _)) = None
headKeyIdent (HkRigid _) = None

export
headBucketKey : Option HeadKey -> Option RegKey
headBucketKey None = Some (RegKey [] [])
headBucketKey (Some (HkDecl key)) = Some (regKeyOfTab key)
headBucketKey (Some (HkRigid _)) = None

-- ── Deliberately NOT added, with the table each omission affects ───────────
--   * NO `Display` for `Ident`/`RegKey` — see `Ident` in `frontend/ast.mdk`:
--     user-facing rendering is A-2.8's decision, and a derived instance would
--     silently become the answer at the first interpolation. Affects A-2.8's
--     ambiguity diagnostic, which must choose a rendering explicitly.
--   * NO adjust/alter combinator (read-modify-write in one pass). Every target
--     table's writer is a plain overwrite or, for the multi-valued ones, an
--     `mregAdd`; the interface parameter-kinds table is the closest thing to a
--     read-modify-write and its writer replaces the
--     whole slot list. Add it when a conversion actually needs it rather than
--     shipping an untested combinator.
--   * NO ordered/insertion-order enumeration. `rejectCyclicAliases` +
--     `emitCyclicAliasErrors` (`types/typecheck.mdk`) are the one known pair
--     that depends on enumeration order; the module doc-comment above makes
--     that a stated obligation of THAT unit's PR rather than a guarantee this
--     type silently fails to provide. A key-order side list is trivial to add
--     next to the registry in that one conversion; baking a second ordering
--     into every registry is not.
--     ✅ ANSWERED by A-2.3, and not with a side list: that conversion keeps
--     the assoc list and re-keys it (`TabKey` above), so the enumeration
--     order is unchanged by construction and `rejectCyclicAliases` needed no
--     ordering guarantee from this module at all. The bullet stands for the
--     NEXT conversion that does swap a representation.
--   * NO multi-bucket delete — no target table removes a value from a multi-bucket
--     (`ImplUniverse`'s buckets, the interface-dispatch table and `methodReqCountRef` are
--     grow-only within a run; the first is rebuilt per read/build rather than
--     reset, the other two cleared wholesale by the module mint, `freshModuleCtx`).

-- ── Doctest fixtures ───────────────────────────────────────────────────────
-- These `Ident`s exist only to give the doctests below short, readable
-- expressions. Each pair differs from its sibling along exactly ONE axis
-- (Ns, IdentOrigin, or name) so each doctest isolates one collision
-- dimension.
--
-- ⚠️ Every module-origin fixture is minted through `mkIdent`, because that is
-- now the ONLY way to obtain a module origin at all — `IdentModule` is
-- private to `frontend/ast.mdk`. `mkIdent` is partial, so the fixtures need a
-- total fallback; `identBuiltinFixture` is a WELL-FORMED identity with a name
-- no assertion below uses, so a fixture that silently fell back would show up
-- as the WRONG identity (every fixture would collapse onto one row and
-- `regSize regAllNs == 7`, the `regBoth*` lookups and the `regShift` pair
-- would all fail) rather than as a crash. That is checked, not assumed: see
-- the `mkIdent`-is-Some doctest in the F1 block below.
identBuiltinFixture : Ns -> String -> Ident
identBuiltinFixture ns name = Ident ns identOriginBuiltin name

identIn : Ns -> String -> String -> Ident
identIn ns mid name =
  optionOrElse
    (_ => identBuiltinFixture ns "__fixture_fallback__")
    (mkIdent ns (OriginModule mid) name)

identTypeFooM : Ident
identTypeFooM = identIn NsType "m" "Foo"

identIfaceFooM : Ident
identIfaceFooM = identIn NsIface "m" "Foo"

identTypeFooN : Ident
identTypeFooN = identIn NsType "n" "Foo"

identTypeBarM : Ident
identTypeBarM = identIn NsType "m" "Bar"

identTypeFooBuiltin : Ident
identTypeFooBuiltin = identBuiltinFixture NsType "Foo"

-- ALL SEVEN namespaces at the SAME origin and the SAME name — the fixture the
-- namespace doctests below discriminate over. `size` is the exact spelling
-- `Ns`'s doc-comment (`frontend/ast.mdk`) uses for the field-vs-method case,
-- measured to check clean in one file.
identSizeIn : Ns -> Ident
identSizeIn ns = identIn ns "m" "size"

allNsIdents : List Ident
allNsIdents = map identSizeIn [
  NsType, NsIface, NsMethod, NsCtor, NsField, NsValue, NsEffect
]

-- Adversarial: two DIFFERENT Idents whose (origin-module, name) pair shifts
-- a character across the module/name boundary — `"ab" ++ "c" == "a" ++
-- "bc"`. A naive un-prefixed concatenation of fields WOULD collide these;
-- `identKey`'s `lenKey`-prefixing does not.
identShiftA : Ident
identShiftA = identIn NsType "ab" "c"

identShiftB : Ident
identShiftB = identIn NsType "a" "bc"

regBothNs : Registry Int
regBothNs = regInsert identIfaceFooM 2 (regInsert identTypeFooM 1 regEmpty)

regBothOrigin : Registry Int
regBothOrigin = regInsert identTypeFooN 20 (regInsert identTypeFooM 10 regEmpty)

regOriginKinds : Registry Int
regOriginKinds =
  regInsert identTypeFooBuiltin 3 (regInsert identTypeFooM 1 regEmpty)

regBothNames : Registry Int
regBothNames =
  regInsert identTypeBarM 200 (regInsert identTypeFooM 100 regEmpty)

regShift : Registry Int
regShift = regInsert identShiftB 2 (regInsert identShiftA 1 regEmpty)

-- ── #607 conflation fixtures: WHICH position is absent must key differently ─
-- `interface Ix a b` with two CALL-channel obligations, each ground in ONE
-- argument and undetermined in the other. These are the two keys the
-- `Ident × [Option Ident]` row (module doc-comment) says must stay apart, in
-- the encoding it prescribes: identities = iface :: present heads, ordinals =
-- arity :: the present positions' 0-based indices.
identIfaceIxM : Ident
identIfaceIxM = identIn NsIface "m" "Ix"

identTypeIntM : Ident
identTypeIntM = identIn NsType "m" "Int"

-- `Ix Int b0` — argument 0 present (head `Int`), argument 1 undetermined.
keyIxIntUndet : RegKey
keyIxIntUndet = regKeyNAt [identIfaceIxM, identTypeIntM] [2, 0]

-- `Ix a0 Int` — argument 0 undetermined, argument 1 present (head `Int`).
keyIxUndetInt : RegKey
keyIxUndetInt = regKeyNAt [identIfaceIxM, identTypeIntM] [2, 1]

-- What the `[Ident]` shape would have produced for BOTH of the above: the
-- present heads only, with no record of which position they came from.
keyIxPresentOnly : RegKey
keyIxPresentOnly = regKeyN [identIfaceIxM, identTypeIntM]

regIxUndet : Registry Int
regIxUndet = regInsertK keyIxUndetInt 2 (regInsertK keyIxIntUndet 1 regEmpty)

-- The rigid-position and head-bucket fixtures (`keyIxNoDecl`,
-- `identTypeLowerAM`, `keyIxDeclAOnly`, `keyIxBareAOnly`, `headDeclFoo`,
-- `headBareFoo`, `headRigidA`) live with the assertions that are their only
-- consumers, in `compiler/types/registry_test.mdk`.

-- One entry per namespace, all under origin `m` and name `size`: any two
-- namespace tags collapsing into one makes this registry SMALLER than seven.
regAllNs : Registry Int
regAllNs = regFromEntries (zipNsValues allNsIdents 1)

zipNsValues : List Ident -> Int -> List (RegKey, Int)
zipNsValues [] _ = []
zipNsValues (i :: rest) n = (regKeyOf i, n) :: zipNsValues rest (n + 1)

-- Composite-key fixtures: the same identity at two different ordinal slots,
-- and two different identity TUPLES sharing a member.
regSlots : Registry Int
regSlots =
  regInsertK
    (regKeyAt identIfaceFooM 1)
    11
    (regInsertK (regKeyAt identIfaceFooM 0) 10 regEmpty)

regPairs : Registry Int
regPairs =
  regInsertK
    (regKeyN [identIfaceFooM, identTypeBarM])
    2
    (regInsertK (regKeyN [identIfaceFooM, identTypeFooM]) 1 regEmpty)

-- mregAdd, called in OPPOSITE orders under the SAME Ident with the SAME two
-- values — demonstrates no registration is lost to call order.
mregOrderA : MultiRegistry Int
mregOrderA = mregAdd identTypeFooM 2 (mregAdd identTypeFooM 1 mregEmpty)

mregOrderB : MultiRegistry Int
mregOrderB = mregAdd identTypeFooM 1 (mregAdd identTypeFooM 2 mregEmpty)

-- ── F1: neither non-identity can become an identity ────────────────────────
-- `identOriginOf` is total and REFUSES both non-identities, so no `Ident`
-- exists that would render to a shared constant key.
-- ⚠️ This replaces a doctest the first cut of this file shipped
-- (`regLookup identTypeFooUnresolved regAllOriginKinds == Some 2`) which
-- SPECIFIED the prohibited behaviour: it asserted that an `OriginUnresolved`
-- identity keys a registry row, i.e. exactly the collision
-- `resolve.mdk`'s consumer rule and `DICT-SEMANTICS.md` §8 I6.3 forbid.
--
-- ⚠️ The refusal is the LAST WORD on the two non-identities, not a backstop
-- for them: `IdentModule` is private to `frontend/ast.mdk`, so `IdentModule
-- ""` is not spellable anywhere and a doctest asserting how it keys could not
-- be written even if someone wanted to. Round 1's F1 residual is closed at the
-- type. What these pin is that the MINT still refuses both — the property the
-- privacy of the constructor rests on.
--
-- ⚠️ ONLY THE `OriginUnresolved` ARM IS STILL HERE, and it is here because it
-- cannot be anywhere else: `test/typecheck_compiler_source.sh`'s #1110
-- producer ratchet pins the set of tracked files carrying a non-comment
-- `OriginUnresolved` mention, and a `test` block is live code. The
-- empty-module arm, the builtin arm, and the fixture-fallback guard are in
-- `compiler/types/registry_test.mdk`.
-- > identOriginOf OriginUnresolved
-- None
-- > mkIdent NsType OriginUnresolved "Foo"
-- None

-- Round-trip: insert then lookup under the SAME Ident finds the value; a
-- DIFFERENT Ident (differing only in name) finds nothing.
-- > regLookup identTypeFooM (regInsert identTypeFooM 42 regEmpty)
-- Some 42
-- > regLookup identTypeBarM (regInsert identTypeFooM 42 regEmpty)
-- None

-- Two Idents differing ONLY in Ns (same origin, same name) do not collide:
-- both coexist and each lookup finds its own value.
-- > regLookup identTypeFooM regBothNs
-- Some 1
-- > regLookup identIfaceFooM regBothNs
-- Some 2

-- ── F2: ALL SEVEN namespaces discriminate ──────────────────────────────────
-- The size assertion is the one that cannot be passed by a broken `nsTag`:
-- ANY two tags rendering alike makes one entry overwrite the other and the
-- count drops. The seven lookups then pin WHICH value each namespace holds.
--
-- A version of this file exercising only `NsType`/`NsIface` is what this is
-- MEASURED against (`git show <that commit>:compiler/types/registry.mdk`,
-- run 2026-08-03), not relayed: `nsTag NsMethod = NsCtor = NsField = NsValue
-- = "type"` gave **23/23 passed, exit 0**, and so did `nsTag NsField =
-- "method"` — the exact field-vs-method collision `Ns`'s doc-comment gives as
-- the REASON six namespaces exist. Against this file's doctests AS THEY STOOD
-- BEFORE the unit-test-shaped half was split into `registry_test.mdk` the same two
-- mutations give 73/80 and 76/80, both exit 1; the counts are the measurement
-- as taken, not a claim about the current corpus.
-- > regSize regAllNs
-- 7
-- > regLookup (identSizeIn NsType) regAllNs
-- Some 1
-- > regLookup (identSizeIn NsIface) regAllNs
-- Some 2
-- > regLookup (identSizeIn NsMethod) regAllNs
-- Some 3
-- > regLookup (identSizeIn NsCtor) regAllNs
-- Some 4
-- > regLookup (identSizeIn NsField) regAllNs
-- Some 5
-- > regLookup (identSizeIn NsValue) regAllNs
-- Some 6
-- > regLookup (identSizeIn NsEffect) regAllNs
-- Some 7

-- Two Idents differing ONLY in IdentOrigin's module string do not collide.
-- > regLookup identTypeFooM regBothOrigin
-- Some 10
-- > regLookup identTypeFooN regBothOrigin
-- Some 20

-- Both IdentOrigin KINDS (module / builtin) coexist under the same Ns +
-- name — the origin TAG, not just the module string, is part of the key.
-- > regLookup identTypeFooM regOriginKinds
-- Some 1
-- > regLookup identTypeFooBuiltin regOriginKinds
-- Some 3

-- ⚠️ THE ORIGIN TAG IS NOW REDUNDANT BY CONSTRUCTION, AND THIS IS THE ONLY
-- THING THAT TESTS IT. Until `IdentOrigin`'s constructors went private, the
-- doctest here was `identKey identTypeFooBuiltin /= identKey (Ident NsType
-- (IdentModule "") "Foo")` — a hand-built ill-formed identity that had to be
-- kept off the builtin's row. That expression no longer COMPILES (the
-- constructor is private), which is the point of the change. But it took the
-- tag's only coverage with it: every module id is now non-empty, so
-- `originModuleOf` alone already separates builtin from every module, and
-- MEASURED 2026-08-03 the mutation `originTag = identOriginFold "module" (_
-- => "module")` gives 92/93 — every PROPERTY-level doctest in this file still
-- passes, and the single failure was the byte-shape assertion that pins the
-- tag's four netstrings. The tag is therefore defense in depth in exactly the
-- sense the count prefix is (see the module doc-comment): it keeps the
-- builtin/module distinction from resting on the emptiness of one field, so a
-- future third `IdentOrigin` inhabitant cannot quietly alias onto the builtin.
-- Pinning it needs a BYTE-SHAPE assertion, because no property-level one can
-- see it — that assertion, and the count-prefix ones beside it, are in
-- `compiler/types/registry_test.mdk`.

-- Two Idents differing ONLY in name do not collide.
-- > regLookup identTypeFooM regBothNames
-- Some 100
-- > regLookup identTypeBarM regBothNames
-- Some 200

-- Adversarial boundary-shift case: the two entries stay apart because
-- `identKey` itself differs — that half is asserted in `registry_test.mdk`.
-- > regLookup identShiftA regShift
-- Some 1
-- > regLookup identShiftB regShift
-- Some 2

-- ── F3: #607 — two vectors differing only in WHICH position is absent ───────
-- THE assertion that would have caught the `Ident × [Ident]` row. Both keys
-- carry the SAME identities (`Ix`, `Int`) and differ only in which argument
-- position the present head came from, which under the wrong row would have
-- made them one key and silently dropped one ambiguity diagnostic. See
-- `TYPECHECK-TARGET-ARCHITECTURE.md` §11.1 for the derivation.
-- > regSize regIxUndet
-- 2
-- > regLookupK keyIxIntUndet regIxUndet
-- Some 1
-- > regLookupK keyIxUndetInt regIxUndet
-- Some 2

-- The key the DISCARDED `[Ident]` shape would have produced for BOTH of the
-- #607 vectors above is a THIRD key, distinct from either: dropping the
-- positions does not merely conflate the two, it also aliases nothing else, so
-- no existing assertion about `regKeyN` could have detected the loss.
-- > regLookupK keyIxPresentOnly regIxUndet
-- None
-- > regSize (regInsertK keyIxPresentOnly 3 regIxUndet)
-- 3

-- ── F3: composite keys ─────────────────────────────────────────────────────
-- Same identity, different ORDINAL slot: two rows, each found by its own key.
-- > regSize regSlots
-- 2
-- > regLookupK (regKeyAt identIfaceFooM 0) regSlots
-- Some 10
-- > regLookupK (regKeyAt identIfaceFooM 1) regSlots
-- Some 11

-- Identity TUPLES: two pairs sharing their first member stay apart, and a
-- one-element tuple is the same key as the plain identity form.
-- > regSize regPairs
-- 2
-- > regLookupK (regKeyN [identIfaceFooM, identTypeFooM]) regPairs
-- Some 1
-- > regLookupK (regKeyN [identIfaceFooM, identTypeBarM]) regPairs
-- Some 2
-- > regLookupK (regKeyN [identIfaceFooM]) (regInsert identIfaceFooM 7 regEmpty)
-- Some 7

-- ── F3: delete / filter / fromEntries / merge / size ────────────────────────
-- > regSize (regDelete identTypeFooM regBothNs)
-- 1
-- > regLookup identTypeFooM (regDelete identTypeFooM regBothNs)
-- None
-- > regLookup identIfaceFooM (regDelete identTypeFooM regBothNs)
-- Some 2
-- > regSize (regDelete identTypeFooN regBothNs)
-- 2
-- > regSize (regFilter (e => snd e > 1) regBothNs)
-- 1
-- > regLookup identIfaceFooM (regFilter (e => snd e > 1) regBothNs)
-- Some 2
-- > regSize (regFromEntries (regEntries regBothNs))
-- 2
-- > regLookup identTypeFooM (regFromEntries (regEntries regBothNs))
-- Some 1

-- regMerge is right-biased on a shared key and keeps both sides' unique keys.
-- > regSize (regMerge regBothNs regBothNames)
-- 3
-- > regLookup identTypeFooM (regMerge regBothNs regBothNames)
-- Some 100
-- > regLookup identIfaceFooM (regMerge regBothNs regBothNames)
-- Some 2
-- > regLookup identTypeBarM (regMerge regBothNs regBothNames)
-- Some 200

-- mregAdd never drops a registration to call order: both orders keep BOTH
-- values, and a key never registered under holds nothing. (The multiset
-- equality of the two orders is asserted in `registry_test.mdk`.)
-- > listLen (mregLookup identTypeFooM mregOrderA)
-- 2
-- > listLen (mregLookup identTypeFooM mregOrderB)
-- 2
-- > mregLookup identTypeBarM mregOrderA
-- []

-- ── F3: MultiRegistry enumeration and union ────────────────────────────────
-- > mregSize (mregAdd identIfaceFooM 9 mregOrderA)
-- 2
-- > mregSize (mregMerge mregOrderA (mregAdd identTypeBarM 5 mregEmpty))
-- 2
-- > mregLookup identTypeBarM (mregMerge mregOrderA (mregAdd identTypeBarM 5 mregEmpty))
-- [5]
-- > mregLookupK (regKeyAt identIfaceFooM 0) (mregAddK (regKeyAt identIfaceFooM 0) 4 mregEmpty)
-- [4]

-- SetRegistry: membership, size, enumeration, union.
-- > sregSize (sregAdd identTypeFooM (sregAdd identTypeBarM sregEmpty))
-- 2
-- > sregSize (sregAdd identTypeFooM (sregAdd identTypeFooM sregEmpty))
-- 1
-- > sregSize (sregAdd (identSizeIn NsField) (sregAdd (identSizeIn NsMethod) sregEmpty))
-- 2
-- > sregSize (sregMerge (sregAdd identTypeFooM sregEmpty) (sregAdd identTypeBarM sregEmpty))
-- 2

-- ── F4: TabKey — the assoc-list half (A-2.3's two tables) ──────────────────
-- Fixtures mirror the `Ident` ones above: `tabA`/`tabZ` are the SAME bare name
-- `Box` declared by two unrelated modules, which is the #1069/#1090/#1070
-- shape verbatim; `tabU` is what a flat/single-file driver mints for that same
-- name (no identity at all).
tabA : TabKey
tabA = tabKeyOf NsType (OriginModule "apub") "Box"

tabZ : TabKey
tabZ = tabKeyOf NsType (OriginModule "zopapub") "Box"

-- ⚠️ Spelled with the CONSTRUCTOR rather than as `tabKeyOf NsType
-- OriginUnresolved "Box"`, deliberately: `test/typecheck_compiler_source.sh`'s
-- #1110 ratchet pins the set of FILES carrying a non-comment `OriginUnresolved`
-- mention, and that ratchet is about `Ty`-layer node CONSTRUCTION — allow-listing
-- a whole file for one test fixture would excuse every future mention in it too.
-- Nothing is lost: the mint's own `OriginUnresolved` behaviour is asserted
-- directly in the F4 block below, and `TkBare NsType "Box"` is exactly what that
-- assertion says the mint returns.
tabU : TabKey
tabU = TkBare NsType "Box"

tabIfaceA : TabKey
tabIfaceA = tabKeyOf NsIface (OriginModule "apub") "Box"

-- `zopapub` registered LAST, so it is at the FRONT of the prepend — the exact
-- table state that makes the bare-name lookup answer with the wrong module's
-- row today.
tabTable : List (TabKey, Int)
tabTable = [(tabZ, 2), (tabA, 1)]

-- The mint is total, and each of the three origin cases lands where it must.
-- The other two cases are in `registry_test.mdk`; this one stays here because
-- the #1110 producer ratchet pins the file set carrying a live
-- `OriginUnresolved` mention, and a `test` block is live code.
-- > tabKeyOf NsType OriginUnresolved "Box"
-- TkBare NsType "Box"

-- 🚨 THE DRAIN, in one assertion: the shadower is at the FRONT of the list and
-- the lookup still answers with the row whose module actually declared the
-- head being elaborated.
-- > lookupTab tabA tabTable
-- Some 1
-- > lookupTab tabZ tabTable
-- Some 2

-- An identity-bearing key NEVER matches a bare row, and a bare key never
-- matches an identity-bearing one — in BOTH directions, so neither half can
-- silently answer for the other.
-- > lookupTab tabU tabTable
-- None
-- > lookupTab tabA [(tabU, 7)]
-- None
-- > lookupTab tabU [(tabU, 7)]
-- Some 7

-- A miss is a MISS: nothing degrades to a name match.
-- > lookupTab (tabKeyOf NsType (OriginModule "other") "Box") tabTable
-- None
-- > lookupTab tabIfaceA tabTable
-- None
-- > lookupTab tabIfaceA [(tabIfaceA, 5)]
-- Some 5

-- Namespace discriminates on the BARE half too (`TkBare` carries its `Ns`).
-- > lookupTab (tabKeyOf NsIface OriginUnresolved "Box") [(tabU, 7)]
-- None

-- First match wins, so a prepend still shadows an earlier entry under the SAME
-- identity — the overlay ordering both converted tables rely on.
-- > lookupTab tabA ((tabA, 99) :: tabTable)
-- Some 99

-- `tabKeyName` reads the bare name out of either half.
-- > tabKeyName tabA
-- "Box"
-- > tabKeyName tabU
-- "Box"

-- ── F5: RegKey over TabKey — the COMPOSITE half of A-2.4 ──────────────────
-- The interface parameter-kinds table's real key shape: an INTERFACE identity plus a
-- parameter-SLOT ordinal. `slotGA`/`slotPA` are the same slot of two
-- same-named interfaces declared by two unrelated modules — the #1257 shape
-- verbatim; `slotUA` is what the flat/single-file driver mints for that same
-- interface (no identity at all).
ifaceG : TabKey
ifaceG = tabKeyOf NsIface (OriginModule "gmod") "Same"

ifaceP : TabKey
ifaceP = tabKeyOf NsIface (OriginModule "pmod") "Same"

-- Spelled with the CONSTRUCTOR, not `tabKeyOf NsIface OriginUnresolved "Same"`,
-- for the reason `tabU` above gives: `test/typecheck_compiler_source.sh`'s
-- #1110 ratchet pins the FILE SET carrying a non-comment `OriginUnresolved`
-- mention. Nothing is lost — the mint's `OriginUnresolved` behaviour is
-- asserted directly in F4 above, and `TkBare NsIface "Same"` is exactly what
-- that assertion says it returns.
ifaceU : TabKey
ifaceU = TkBare NsIface "Same"

slotGA : RegKey
slotGA = regKeyTabAt ifaceG 0

slotPA : RegKey
slotPA = regKeyTabAt ifaceP 0

slotUA : RegKey
slotUA = regKeyTabAt ifaceU 0

-- `gmod` registered LAST, so it is at the FRONT of the prepend — the table
-- state that makes the bare-name lookup answer with the wrong module's slot
-- kinds today (#1257).
slotTable : List (RegKey, Int)
slotTable = [(slotGA, 2), (slotPA, 1)]

-- 🚨 THE #1257 DRAIN, in one assertion: the shadower is at the FRONT and the
-- lookup still answers with the interface the impl actually names.
-- > lookupReg slotPA slotTable
-- Some 1
-- > lookupReg slotGA slotTable
-- Some 2

-- The ORDINAL discriminates: slot 1 of the same interface is a different key.
-- > lookupReg (regKeyTabAt ifaceP 1) slotTable
-- None
-- > lookupReg (regKeyTabAt ifaceP 1) ((regKeyTabAt ifaceP 1, 9) :: slotTable)
-- Some 9

-- First match wins, so a prepend still shadows under the SAME key — the
-- front-overlay ordering the registration of interface parameter kinds relies on.
-- > lookupReg slotPA ((slotPA, 99) :: slotTable)
-- Some 99

-- An identity-bearing key NEVER matches a bare row and vice versa, in BOTH
-- directions — the same structural exclusion `tabKeyEq` gives the assoc-list
-- half, now through `RegKey`.
-- > lookupReg slotUA slotTable
-- None
-- > lookupReg slotPA [(slotUA, 7)]
-- None
-- > lookupReg slotUA [(slotUA, 7)]
-- Some 7

-- ...and the SAME exclusion holds through the RENDERED path, which is what an
-- `OrdMap`-backed `Registry`/`SetRegistry` actually compares. This is the
-- assertion that would catch a `tabKeyRender` whose bare arm collided with an
-- identity arm — `tabKeyEq` is not consulted at all down here.
-- > regSize (regInsertK slotUA 7 (regInsertK slotPA 1 (regInsertK slotGA 2 regEmpty)))
-- 3
-- > regLookupK slotUA (regInsertK slotUA 7 (regInsertK slotPA 1 regEmpty))
-- Some 7
-- > regLookupK slotPA (regInsertK slotUA 7 (regInsertK slotPA 1 regEmpty))
-- Some 1

-- `tabKeyRender`'s bare arm is four netstrings with a `bare` tag that
-- `originTag` cannot produce. (Its identity arm being `identKey` verbatim, and
-- the namespace still discriminating through the render, are asserted in
-- `registry_test.mdk`.)
-- > tabKeyRender (TkBare NsType "Foo")
-- "4:type4:bare0:3:Foo"

-- 🚨 A BLANK LINE BETWEEN A DOCTEST AND THE PROSE UNDER IT IS PART OF THE
-- ASSERTION, NOT SPACING — the trap this file paid for, kept here because
-- every doctest above and below is exposed to it. A doctest's
-- expected block runs to the next bare `--`, blank line, or `-- >` line
-- (`splitIntoBlocks`/`extractGo`, `compiler/tools/doctest.mdk`), so an
-- unseparated prose paragraph underneath is SWALLOWED INTO the expected text
-- and the example fails with `expected: True <six lines of prose>` /
-- `actual: True`. Two changes, each green alone, can produce it: one appends a
-- count-prefix example and the other prepends a header below it, and git merges
-- the two seams unseparated — a conflict-free merge that no gate on either
-- branch could have seen. Derive
-- the whole file's exposure rather than eyeballing this one site: every
-- example's expected block, and any with more than one line, falls out of
-- replaying those two functions over the comment stream.

-- ── F5: HeadKey — the head-tycon projection's key (A-2.2) ──────────────────
-- Fixtures mirror the `TabKey` ones above, because the declaration half of a
-- `HeadKey` IS a `TabKey`: `headA`/`headZ` are the SAME bare head name `Box`
-- declared by two unrelated modules — the #1069/#1090/#1070 collision shape
-- verbatim, and the reason the projection had to widen at all.
--
-- ⚠️ `headU` is spelled with the CONSTRUCTORS, not as `headKeyOfCon
-- OriginUnresolved "Box"`, for the reason `tabU` above gives: the #1110
-- ratchet in `test/typecheck_compiler_source.sh` pins the SET OF FILES
-- carrying a non-comment `OriginUnresolved` mention. Nothing is lost — the
-- mint's own answer for that origin is asserted in `registry_test.mdk` via
-- `OriginModule ""`, the other input `mkIdent` refuses, and both land in the
-- same half.
headA : HeadKey
headA = headKeyOfCon (OriginModule "apub") "Box"

headZ : HeadKey
headZ = headKeyOfCon (OriginModule "zopapub") "Box"

headU : HeadKey
headU = HkDecl (TkBare NsType "Box")

-- 🚨 ANSWER-PRESERVATION IS STRUCTURAL, AND THE DOCTESTS BELOW ONLY
-- ILLUSTRATE IT. The proof is that `headKeyName` inverts the mint on the name,
-- unconditionally and for every input either projection can see:
--
--   * `headKeyOfCon o n = HkDecl (tabKeyOf NsType o n)`, and `tabKeyOf` puts
--     `n` in whichever half it picks (`TkIdent (Ident _ _ n)` via `mkIdent`,
--     or `TkBare _ n`), so `tabKeyName` — and therefore `headKeyName` —
--     returns that same `n` whatever the origin was.  No origin can route `n`
--     anywhere `headKeyName` does not read it back out.
--   * `headKeyName (HkRigid n) = n` by its own clause.
--
-- Since those are the only two ways a `HeadKey` is built, `headKeyName` of the
-- new key is the `String` the old `Option String` projection returned, at
-- every call site, with no case analysis left over. The list below is one
-- witness per class the two projections actually produce — a module-declared
-- head, a second module's same-named head, an identity-less head, a rigid
-- variable, and a builtin tuple head — not the argument itself.
-- > map headKeyName [headA, headZ, headU, HkRigid "a", headKeyOfCon OriginBuiltin "__tuple2__"]
-- ["Box", "Box", "Box", "a", "__tuple2__"]

-- `headKeyIdent` (#1319 unit 3): the identity a head carries, for a consumer
-- selecting a ROW rather than keying a bucket.  BOTH identity-less inhabitants
-- answer `None`, which is `tabKeyEq`'s absence rule at the row layer rather
-- than a fallback.  (That two modules' same-named heads give DIFFERENT
-- identities — the whole discrimination the record lookup in
-- `types/typecheck.mdk` buys from it — is asserted in `registry_test.mdk`.)
-- > headKeyIdent headU
-- None
-- > headKeyIdent (HkRigid "a")
-- None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ns" true) (mem "Ident" true) (mem "IdentOrigin" false) (mem "TyConOrigin" true) (mem "identOriginOf" false) (mem "identOriginFold" false) (mem "identOriginBuiltin" false) (mem "mkIdent" false) (mem "TabKey" true) (mem "tabKeyOf" false) (mem "tabKeyName" false) (mem "tabKeyEq" false) (mem "lookupTab" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "lenKey4" false) (mem "listLen" false) (mem "joinWith" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "get" false) (mem "insert" false) (mem "delete" false) (mem "mapWithKey" false) (mem "values" false))))
(DUse false (UseAlias ("map") "Map"))
(DTypeSig false "nsTag" (TyFun (TyCon "Ns") (TyCon "String")))
(DFunDef false "nsTag" ((PCon "NsType")) (ELit (LString "type")))
(DFunDef false "nsTag" ((PCon "NsIface")) (ELit (LString "iface")))
(DFunDef false "nsTag" ((PCon "NsMethod")) (ELit (LString "method")))
(DFunDef false "nsTag" ((PCon "NsCtor")) (ELit (LString "ctor")))
(DFunDef false "nsTag" ((PCon "NsField")) (ELit (LString "field")))
(DFunDef false "nsTag" ((PCon "NsValue")) (ELit (LString "value")))
(DFunDef false "nsTag" ((PCon "NsEffect")) (ELit (LString "effect")))
(DTypeSig false "originTag" (TyFun (TyCon "IdentOrigin") (TyCon "String")))
(DFunDef false "originTag" ((PVar "origin")) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString "builtin"))) (ELam (PWild) (ELit (LString "module")))) (EVar "origin")))
(DTypeSig false "originModuleOf" (TyFun (TyCon "IdentOrigin") (TyCon "String")))
(DFunDef false "originModuleOf" ((PVar "origin")) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString ""))) (ELam ((PVar "m")) (EVar "m"))) (EVar "origin")))
(DTypeSig true "identKey" (TyFun (TyCon "Ident") (TyCon "String")))
(DFunDef false "identKey" ((PCon "Ident" (PVar "ns") (PVar "origin") (PVar "name"))) (EApp (EApp (EApp (EApp (EVar "lenKey4") (EApp (EVar "nsTag") (EVar "ns"))) (EApp (EVar "originTag") (EVar "origin"))) (EApp (EVar "originModuleOf") (EVar "origin"))) (EVar "name")))
(DTypeSig false "tabKeyRender" (TyFun (TyCon "TabKey") (TyCon "String")))
(DFunDef false "tabKeyRender" ((PCon "TkIdent" (PVar "ident"))) (EApp (EVar "identKey") (EVar "ident")))
(DFunDef false "tabKeyRender" ((PCon "TkBare" (PVar "ns") (PVar "name"))) (EApp (EApp (EApp (EApp (EVar "lenKey4") (EApp (EVar "nsTag") (EVar "ns"))) (ELit (LString "bare"))) (ELit (LString ""))) (EVar "name")))
(DTypeSig true "tabKeys" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "String")))
(DFunDef false "tabKeys" ((PVar "keys")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "tabKeyRender")) (EVar "keys"))))
(DTypeSig false "ordKey" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "ordKey" ((PVar "n")) (EApp (EVar "lenKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))
(DData Public "RegKey" () ((variant "RegKey" (ConPos (TyApp (TyCon "List") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "RegKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegKey" (PVar "$der$a0") (PVar "$der$a1")) (PCon "RegKey" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "RegKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegKey" (PVar "$der$a0") (PVar "$der$a1")) (PCon "RegKey" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "RegKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegKey" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RegKey ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig false "regKeyOf" (TyFun (TyCon "Ident") (TyCon "RegKey")))
(DFunDef false "regKeyOf" ((PVar "ident")) (EApp (EApp (EVar "RegKey") (EListLit (EApp (EVar "TkIdent") (EVar "ident")))) (EListLit)))
(DTypeSig false "regKeyN" (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyCon "RegKey")))
(DFunDef false "regKeyN" ((PVar "idents")) (EApp (EApp (EVar "RegKey") (EApp (EApp (EVar "map") (EVar "TkIdent")) (EVar "idents"))) (EListLit)))
(DTypeSig false "regKeyAt" (TyFun (TyCon "Ident") (TyFun (TyCon "Int") (TyCon "RegKey"))))
(DFunDef false "regKeyAt" ((PVar "ident") (PVar "slot")) (EApp (EApp (EVar "RegKey") (EListLit (EApp (EVar "TkIdent") (EVar "ident")))) (EListLit (EVar "slot"))))
(DTypeSig false "regKeyNAt" (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "RegKey"))))
(DFunDef false "regKeyNAt" ((PVar "idents") (PVar "ords")) (EApp (EApp (EVar "RegKey") (EApp (EApp (EVar "map") (EVar "TkIdent")) (EVar "idents"))) (EVar "ords")))
(DTypeSig true "regKeyOfTab" (TyFun (TyCon "TabKey") (TyCon "RegKey")))
(DFunDef false "regKeyOfTab" ((PVar "key")) (EApp (EApp (EVar "RegKey") (EListLit (EVar "key"))) (EListLit)))
(DTypeSig false "regKeyTabAt" (TyFun (TyCon "TabKey") (TyFun (TyCon "Int") (TyCon "RegKey"))))
(DFunDef false "regKeyTabAt" ((PVar "key") (PVar "slot")) (EApp (EApp (EVar "RegKey") (EListLit (EVar "key"))) (EListLit (EVar "slot"))))
(DTypeSig true "regKeyNTab" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "RegKey")))
(DFunDef false "regKeyNTab" ((PVar "keys")) (EApp (EApp (EVar "RegKey") (EVar "keys")) (EListLit)))
(DTypeSig true "regKeyNTabAt" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "RegKey"))))
(DFunDef false "regKeyNTabAt" ((PVar "keys") (PVar "ords")) (EApp (EApp (EVar "RegKey") (EVar "keys")) (EVar "ords")))
(DTypeSig true "regKeyOrdinals" (TyFun (TyCon "RegKey") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "regKeyOrdinals" ((PCon "RegKey" PWild (PVar "ords"))) (EVar "ords"))
(DTypeSig true "regKeyRender" (TyFun (TyCon "RegKey") (TyCon "String")))
(DFunDef false "regKeyRender" ((PCon "RegKey" (PVar "keys") (PVar "ords"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "lenKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "listLen") (EVar "keys")))) (ELit (LString "")))) (EApp (EVar "tabKeys") (EVar "keys"))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "ordKey")) (EVar "ords")))))
(DTypeAlias false "Buckets" ("a") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DTypeSig false "hashStep" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "hashStep" ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "bitAnd") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 31))) (EVar "x"))) (ELit (LInt 70368744177663))))
(DTypeSig false "nsOrdinal" (TyFun (TyCon "Ns") (TyCon "Int")))
(DFunDef false "nsOrdinal" ((PCon "NsType")) (ELit (LInt 1)))
(DFunDef false "nsOrdinal" ((PCon "NsIface")) (ELit (LInt 2)))
(DFunDef false "nsOrdinal" ((PCon "NsMethod")) (ELit (LInt 3)))
(DFunDef false "nsOrdinal" ((PCon "NsCtor")) (ELit (LInt 4)))
(DFunDef false "nsOrdinal" ((PCon "NsField")) (ELit (LInt 5)))
(DFunDef false "nsOrdinal" ((PCon "NsValue")) (ELit (LInt 6)))
(DFunDef false "nsOrdinal" ((PCon "NsEffect")) (ELit (LInt 7)))
(DTypeSig false "tabKeyHash" (TyFun (TyCon "TabKey") (TyCon "Int")))
(DFunDef false "tabKeyHash" ((PCon "TkIdent" (PCon "Ident" (PVar "ns") (PVar "origin") (PVar "name")))) (EApp (EApp (EVar "hashStep") (EApp (EApp (EVar "hashStep") (EApp (EVar "hashString") (EVar "name"))) (EApp (EVar "nsOrdinal") (EVar "ns")))) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LInt 0))) (ELam ((PVar "mid")) (EApp (EVar "hashString") (EVar "mid")))) (EVar "origin"))))
(DFunDef false "tabKeyHash" ((PCon "TkBare" (PVar "ns") (PVar "name"))) (EApp (EApp (EVar "hashStep") (EApp (EVar "hashString") (EVar "name"))) (EBinOp "+" (EApp (EVar "nsOrdinal") (EVar "ns")) (ELit (LInt 8)))))
(DTypeSig false "regKeyHash" (TyFun (TyCon "RegKey") (TyCon "Int")))
(DFunDef false "regKeyHash" ((PCon "RegKey" (PVar "keys") (PVar "ords"))) (EApp (EApp (EVar "ordinalsHash") (EVar "ords")) (EApp (EApp (EVar "tabKeysHash") (EVar "keys")) (ELit (LInt 0)))))
(DTypeSig false "tabKeysHash" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "tabKeysHash" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "tabKeysHash" ((PCons (PVar "k") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "tabKeysHash") (EVar "rest")) (EApp (EApp (EVar "hashStep") (EVar "acc")) (EApp (EVar "tabKeyHash") (EVar "k")))))
(DTypeSig false "ordinalsHash" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "ordinalsHash" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ordinalsHash" ((PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ordinalsHash") (EVar "rest")) (EApp (EApp (EVar "hashStep") (EVar "acc")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "bucketsGet" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "bucketsGet" ((PVar "k") (PVar "table")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EApp (EVar "regKeyHash") (EVar "k"))) (EVar "table"))) (ELam ((PVar "bucket")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "bucket")))))
(DTypeSig false "bucketsUpdate" (TyFun (TyCon "RegKey") (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "a")) (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Buckets") (TyVar "a"))))))
(DFunDef false "bucketsUpdate" ((PVar "k") (PVar "f") (PVar "table")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (clause ((PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EApp (EVar "f") (EApp (EVar "Some") (EVar "v")))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "regKeyHash") (EVar "k"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "h")) (EVar "table")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EApp (EVar "go") (EVar "bucket"))) (EVar "table"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (EVar "table"))))))))
(DTypeSig false "bucketsDelete" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Buckets") (TyVar "a")))))
(DFunDef false "bucketsDelete" ((PVar "k") (PVar "table")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "regKeyHash") (EVar "k"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "h")) (EVar "table")) (arm (PCon "None") () (EVar "table")) (arm (PCon "Some" (PVar "bucket")) () (EMatch (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "k2") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2"))))) (EVar "bucket")) (arm (PList) () (EApp (EApp (EVar "delete") (EVar "h")) (EVar "table"))) (arm (PVar "kept") () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EVar "kept")) (EVar "table")))))))))
(DTypeSig false "bucketsUnordered" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DFunDef false "bucketsUnordered" ((PVar "table")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "values") (EVar "table"))))
(DTypeSig false "bucketsEntries" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DFunDef false "bucketsEntries" ((PVar "table")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "bucketsUnordered") (EVar "table"))))
(DTypeSig false "bucketsSize" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyCon "Int")))
(DFunDef false "bucketsSize" ((PVar "table")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "bucket")) (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EVar "bucket"))))) (ELit (LInt 0))) (EApp (EVar "values") (EVar "table"))))
(DData Public "Registry" ("v") ((variant "Registry" (ConPos (TyApp (TyCon "Buckets") (TyVar "v"))))) ())
(DTypeSig true "regEmpty" (TyApp (TyCon "Registry") (TyVar "v")))
(DFunDef false "regEmpty" () (EApp (EVar "Registry") (EVar "Map.empty")))
(DTypeSig true "regLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "regLookupK" ((PVar "k") (PCon "Registry" (PVar "m"))) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m")))
(DTypeSig true "regLookup" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "regLookup" ((PVar "ident") (PVar "r")) (EApp (EApp (EVar "regLookupK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "r")))
(DTypeSig true "regInsertCheckedK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyTuple (TyApp (TyCon "Registry") (TyVar "v")) (TyCon "Bool"))))))
(DFunDef false "regInsertCheckedK" ((PVar "k") (PVar "v") (PCon "Registry" (PVar "m"))) (ETuple (EApp (EVar "Registry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (EVar "v"))) (EVar "m"))) (EApp (EVar "isSome") (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m")))))
(DTypeSig true "regInsertK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v"))))))
(DFunDef false "regInsertK" ((PVar "k") (PVar "v") (PCon "Registry" (PVar "m"))) (EApp (EVar "Registry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (EVar "v"))) (EVar "m"))))
(DTypeSig false "regInsert" (TyFun (TyCon "Ident") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v"))))))
(DFunDef false "regInsert" ((PVar "ident") (PVar "v") (PVar "r")) (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "v")) (EVar "r")))
(DTypeSig true "regDeleteK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regDeleteK" ((PVar "k") (PCon "Registry" (PVar "m"))) (EApp (EVar "Registry") (EApp (EApp (EVar "bucketsDelete") (EVar "k")) (EVar "m"))))
(DTypeSig false "regDelete" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regDelete" ((PVar "ident") (PVar "r")) (EApp (EApp (EVar "regDeleteK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "r")))
(DTypeSig false "regEntries" (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v")))))
(DFunDef false "regEntries" ((PCon "Registry" (PVar "m"))) (EApp (EVar "bucketsEntries") (EVar "m")))
(DTypeSig true "regSize" (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyCon "Int")))
(DFunDef false "regSize" ((PCon "Registry" (PVar "m"))) (EApp (EVar "bucketsSize") (EVar "m")))
(DTypeSig true "regFilter" (TyFun (TyFun (TyTuple (TyCon "RegKey") (TyVar "v")) (TyCon "Bool")) (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regFilter" ((PVar "p") (PCon "Registry" (PVar "m"))) (EApp (EVar "regFromEntries") (EApp (EApp (EVar "filterList") (EVar "p")) (EApp (EVar "bucketsUnordered") (EVar "m")))))
(DTypeSig true "regFromEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyApp (TyCon "Registry") (TyVar "v"))))
(DFunDef false "regFromEntries" ((PVar "entries")) (EApp (EApp (EVar "regFromEntriesGo") (EVar "entries")) (EVar "regEmpty")))
(DTypeSig false "regFromEntriesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regFromEntriesGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "regFromEntriesGo" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "regFromEntriesGo") (EVar "rest")) (EApp (EApp (EApp (EVar "regInsertK") (EVar "k")) (EVar "v")) (EVar "acc"))))
(DTypeSig true "regMerge" (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regMerge" ((PVar "older") (PCon "Registry" (PVar "newer"))) (EApp (EApp (EVar "regFromEntriesGo") (EApp (EVar "bucketsUnordered") (EVar "newer"))) (EVar "older")))
(DData Public "MultiRegistry" ("v") ((variant "MultiRegistry" (ConPos (TyApp (TyCon "Buckets") (TyApp (TyCon "List") (TyVar "v")))))) ())
(DTypeSig true "mregEmpty" (TyApp (TyCon "MultiRegistry") (TyVar "v")))
(DFunDef false "mregEmpty" () (EApp (EVar "MultiRegistry") (EVar "Map.empty")))
(DTypeSig true "mregAddK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAddK" ((PVar "k") (PVar "v") (PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held"))))) (EVar "m"))))
(DTypeSig false "mregAdd" (TyFun (TyCon "Ident") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAdd" ((PVar "ident") (PVar "v") (PVar "mr")) (EApp (EApp (EApp (EVar "mregAddK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "v")) (EVar "mr")))
(DTypeSig true "mregAppendAll" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregAppendAll" ((PCon "MultiRegistry" (PVar "earlier")) (PCon "MultiRegistry" (PVar "later"))) (EIf (EApp (EVar "isEmpty") (EVar "earlier")) (EApp (EVar "MultiRegistry") (EVar "later")) (EIf (EVar "otherwise") (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "vs"))) (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held")) (EVar "vs")))) (EVar "m")))) (EVar "earlier")) (EApp (EVar "bucketsUnordered") (EVar "later")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mregLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "mregLookupK" ((PVar "k") (PCon "MultiRegistry" (PVar "m"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m"))))
(DTypeSig false "mregLookup" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "mregLookup" ((PVar "ident") (PVar "mr")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "mr")))
(DTypeSig false "mregEntries" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyApp (TyCon "List") (TyVar "v"))))))
(DFunDef false "mregEntries" ((PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "bucketsEntries") (EVar "m")))
(DTypeSig false "mregSize" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyCon "Int")))
(DFunDef false "mregSize" ((PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "bucketsSize") (EVar "m")))
(DTypeSig false "mregMerge" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregMerge" ((PVar "older") (PVar "newer")) (EApp (EApp (EVar "mregMergeGo") (EApp (EVar "mregEntries") (EVar "newer"))) (EVar "older")))
(DTypeSig false "mregMergeGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyApp (TyCon "List") (TyVar "v")))) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregMergeGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "mregMergeGo" ((PCons (PTuple (PVar "k") (PVar "vs")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "mregMergeGo") (EVar "rest")) (EApp (EApp (EApp (EVar "mregAddAll") (EVar "k")) (EVar "vs")) (EVar "acc"))))
(DTypeSig false "mregAddAll" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAddAll" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "mregAddAll" ((PVar "k") (PCons (PVar "v") (PVar "vs")) (PVar "acc")) (EApp (EApp (EApp (EVar "mregAddAll") (EVar "k")) (EVar "vs")) (EApp (EApp (EApp (EVar "mregAddK") (EVar "k")) (EVar "v")) (EVar "acc"))))
(DData Abstract "SetRegistry" () ((variant "SetRegistry" (ConPos (TyApp (TyCon "Buckets") (TyCon "Unit"))))) ())
(DTypeSig false "sregEmpty" (TyCon "SetRegistry"))
(DFunDef false "sregEmpty" () (EApp (EVar "SetRegistry") (EVar "Map.empty")))
(DTypeSig false "sregAddK" (TyFun (TyCon "RegKey") (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregAddK" ((PVar "k") (PCon "SetRegistry" (PVar "m"))) (EApp (EVar "SetRegistry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (ELit LUnit))) (EVar "m"))))
(DTypeSig false "sregAdd" (TyFun (TyCon "Ident") (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregAdd" ((PVar "ident") (PVar "s")) (EApp (EApp (EVar "sregAddK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "s")))
(DTypeSig false "sregSize" (TyFun (TyCon "SetRegistry") (TyCon "Int")))
(DFunDef false "sregSize" ((PCon "SetRegistry" (PVar "m"))) (EApp (EVar "bucketsSize") (EVar "m")))
(DTypeSig false "sregKeys" (TyFun (TyCon "SetRegistry") (TyApp (TyCon "List") (TyCon "RegKey"))))
(DFunDef false "sregKeys" ((PCon "SetRegistry" (PVar "m"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "bucketsEntries") (EVar "m"))))
(DTypeSig true "sregMerge" (TyFun (TyCon "SetRegistry") (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregMerge" ((PVar "older") (PVar "newer")) (EApp (EApp (EVar "sregMergeGo") (EApp (EVar "sregKeys") (EVar "newer"))) (EVar "older")))
(DTypeSig false "sregMergeGo" (TyFun (TyApp (TyCon "List") (TyCon "RegKey")) (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregMergeGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "sregMergeGo" ((PCons (PVar "k") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "sregMergeGo") (EVar "rest")) (EApp (EApp (EVar "sregAddK") (EVar "k")) (EVar "acc"))))
(DData Abstract "SpellingPop" ("a") ((variant "SpellingPop" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")))) (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "spEmpty" (TyApp (TyCon "SpellingPop") (TyVar "a")))
(DFunDef false "spEmpty" () (EApp (EApp (EApp (EVar "SpellingPop") (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)))
(DTypeSig true "spFromProjections" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "SpellingPop") (TyVar "a"))))))
(DFunDef false "spFromProjections" ((PVar "rows") (PVar "floor") (PVar "collided")) (EApp (EApp (EApp (EVar "SpellingPop") (EVar "rows")) (EVar "floor")) (EVar "collided")))
(DTypeSig true "spInsert" (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "a"))))))))
(DFunDef false "spInsert" ((PCon "None") (PVar "spelling") PWild (PVar "payload") (PCon "SpellingPop" (PVar "rows") (PVar "floor") (PVar "collided"))) (EApp (EApp (EApp (EVar "SpellingPop") (EVar "rows")) (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "payload")) (EVar "floor"))) (EVar "collided")))
(DFunDef false "spInsert" ((PCon "Some" (PVar "ident")) (PVar "spelling") (PVar "owner") (PVar "payload") (PCon "SpellingPop" (PVar "rows") (PVar "floor") (PVar "collided"))) (EBlock (DoLet false false (PVar "prior") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EVar "rows")))) (DoLet false false (PVar "next") (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EBinOp "/=" (EApp (EVar "spRowIdent") (EVar "row")) (EVar "ident")))) (EVar "prior")) (EListLit (ETuple (EVar "ident") (EVar "owner") (EVar "payload"))))) (DoLet false false (PVar "collided2") (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "next")) (ELit (LInt 2))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "spelling")) (EVar "collided")))) (EBinOp "::" (EVar "spelling") (EVar "collided")) (EVar "collided"))) (DoExpr (EApp (EApp (EApp (EVar "SpellingPop") (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "next")) (EVar "rows"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "payload")) (EVar "floor"))) (EVar "collided2")))))
(DTypeSig false "spRowIdent" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")) (TyCon "Ident")))
(DFunDef false "spRowIdent" ((PTuple (PVar "ident") PWild PWild)) (EVar "ident"))
(DTypeSig true "spRows" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a"))))))
(DFunDef false "spRows" ((PCon "SpellingPop" (PVar "rows") PWild PWild)) (EVar "rows"))
(DTypeSig true "spFloor" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "spFloor" ((PCon "SpellingPop" PWild (PVar "floor") PWild)) (EVar "floor"))
(DTypeSig true "spCollided" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spCollided" ((PCon "SpellingPop" PWild PWild (PVar "collided"))) (EVar "collided"))
(DTypeSig true "spMap" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "b")))))
(DFunDef false "spMap" ((PVar "f") (PCon "SpellingPop" (PVar "rows") (PVar "floor") (PVar "collided"))) (EApp (EApp (EApp (EVar "SpellingPop") (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "cands")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EApp (EVar "spMapRow") (EVar "f")) (EVar "row")))) (EVar "cands")))) (EVar "rows"))) (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "payload")) (EApp (EVar "f") (EVar "payload")))) (EVar "floor"))) (EVar "collided")))
(DTypeSig false "spMapRow" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")) (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "b")))))
(DFunDef false "spMapRow" ((PVar "f") (PTuple (PVar "ident") (PVar "owner") (PVar "payload"))) (ETuple (EVar "ident") (EVar "owner") (EApp (EVar "f") (EVar "payload"))))
(DTypeSig true "spCandsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a"))))))
(DFunDef false "spCandsOf" ((PVar "spelling") (PVar "pop")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EApp (EVar "spRows") (EVar "pop")))))
(DTypeSig true "spLookupIdent" (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "spLookupIdent" ((PVar "ident") (PVar "spelling") (PVar "pop")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple PWild PWild (PVar "payload")) () (EVar "payload"))))) (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "spRowIdent") (EVar "row")) (EVar "ident")))) (EApp (EApp (EVar "spCandsOf") (EVar "spelling")) (EVar "pop")))))
(DTypeSig true "spLookup" (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "spLookup" ((PCon "Some" (PVar "ident")) (PVar "spelling") (PVar "pop")) (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "spelling")) (EVar "pop")))
(DFunDef false "spLookup" ((PCon "None") (PVar "spelling") (PVar "pop")) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EApp (EVar "spFloor") (EVar "pop"))))
(DTypeSig true "spPayloads" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "spPayloads" ((PVar "pop")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "spelling") (PVar "payload"))) (EMatch (EApp (EApp (EVar "spCandsOf") (EVar "spelling")) (EVar "pop")) (arm (PList) () (EListLit (EVar "payload"))) (arm (PVar "cands") () (EApp (EApp (EVar "map") (ELam ((PTuple PWild PWild (PVar "p"))) (EVar "p"))) (EVar "cands")))))) (EApp (EVar "entries") (EApp (EVar "spFloor") (EVar "pop")))))
(DTypeSig false "regKeyEq" (TyFun (TyCon "RegKey") (TyFun (TyCon "RegKey") (TyCon "Bool"))))
(DFunDef false "regKeyEq" ((PCon "RegKey" (PVar "k1") (PVar "o1")) (PCon "RegKey" (PVar "k2") (PVar "o2"))) (EBinOp "&&" (EApp (EApp (EVar "intsEq") (EVar "o1")) (EVar "o2")) (EApp (EApp (EVar "tabKeysEq") (EVar "k1")) (EVar "k2"))))
(DTypeSig false "intsEq" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "intsEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "intsEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EApp (EVar "intsEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "intsEq" (PWild PWild) (EVar "False"))
(DTypeSig false "tabKeysEq" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "tabKeysEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "tabKeysEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "tabKeyEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "tabKeysEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "tabKeysEq" (PWild PWild) (EVar "False"))
(DTypeSig true "lookupReg" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "lookupReg" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupReg" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "rest"))))
(DData Public "HeadKey" () ((variant "HkDecl" (ConPos (TyCon "TabKey"))) (variant "HkRigid" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "HeadKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "HeadKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "HeadKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HkDecl" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkDecl ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HkRigid" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkRigid ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "headKeyOfCon" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "HeadKey"))))
(DFunDef false "headKeyOfCon" ((PVar "origin") (PVar "name")) (EApp (EVar "HkDecl") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "name"))))
(DTypeSig true "headKeyName" (TyFun (TyCon "HeadKey") (TyCon "String")))
(DFunDef false "headKeyName" ((PCon "HkDecl" (PVar "k"))) (EApp (EVar "tabKeyName") (EVar "k")))
(DFunDef false "headKeyName" ((PCon "HkRigid" (PVar "name"))) (EVar "name"))
(DTypeSig true "headKeyTag" (TyFun (TyCon "HeadKey") (TyCon "String")))
(DFunDef false "headKeyTag" ((PCon "HkDecl" (PCon "TkIdent" (PCon "Ident" PWild (PVar "origin") (PVar "name"))))) (EApp (EApp (EApp (EVar "identOriginFold") (EVar "name")) (ELam ((PVar "m")) (EApp (EApp (EVar "typeTagOf") (EApp (EVar "OriginModule") (EVar "m"))) (EVar "name")))) (EVar "origin")))
(DFunDef false "headKeyTag" ((PCon "HkDecl" (PVar "k"))) (EApp (EVar "tabKeyName") (EVar "k")))
(DFunDef false "headKeyTag" ((PCon "HkRigid" (PVar "name"))) (EVar "name"))
(DTypeSig true "headKeyDecl" (TyFun (TyCon "HeadKey") (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "headKeyDecl" ((PCon "HkDecl" (PVar "key"))) (EApp (EVar "Some") (EVar "key")))
(DFunDef false "headKeyDecl" ((PCon "HkRigid" PWild)) (EVar "None"))
(DTypeSig true "headKeyIdent" (TyFun (TyCon "HeadKey") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "headKeyIdent" ((PCon "HkDecl" (PCon "TkIdent" (PVar "ident")))) (EApp (EVar "Some") (EVar "ident")))
(DFunDef false "headKeyIdent" ((PCon "HkDecl" (PCon "TkBare" PWild PWild))) (EVar "None"))
(DFunDef false "headKeyIdent" ((PCon "HkRigid" PWild)) (EVar "None"))
(DTypeSig true "headBucketKey" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "RegKey"))))
(DFunDef false "headBucketKey" ((PCon "None")) (EApp (EVar "Some") (EApp (EApp (EVar "RegKey") (EListLit)) (EListLit))))
(DFunDef false "headBucketKey" ((PCon "Some" (PCon "HkDecl" (PVar "key")))) (EApp (EVar "Some") (EApp (EVar "regKeyOfTab") (EVar "key"))))
(DFunDef false "headBucketKey" ((PCon "Some" (PCon "HkRigid" PWild))) (EVar "None"))
(DTypeSig false "identBuiltinFixture" (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyCon "Ident"))))
(DFunDef false "identBuiltinFixture" ((PVar "ns") (PVar "name")) (EApp (EApp (EApp (EVar "Ident") (EVar "ns")) (EVar "identOriginBuiltin")) (EVar "name")))
(DTypeSig false "identIn" (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Ident")))))
(DFunDef false "identIn" ((PVar "ns") (PVar "mid") (PVar "name")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "identBuiltinFixture") (EVar "ns")) (ELit (LString "__fixture_fallback__"))))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "mid"))) (EVar "name"))))
(DTypeSig false "identTypeFooM" (TyCon "Ident"))
(DFunDef false "identTypeFooM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "m"))) (ELit (LString "Foo"))))
(DTypeSig false "identIfaceFooM" (TyCon "Ident"))
(DFunDef false "identIfaceFooM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsIface")) (ELit (LString "m"))) (ELit (LString "Foo"))))
(DTypeSig false "identTypeFooN" (TyCon "Ident"))
(DFunDef false "identTypeFooN" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "n"))) (ELit (LString "Foo"))))
(DTypeSig false "identTypeBarM" (TyCon "Ident"))
(DFunDef false "identTypeBarM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "m"))) (ELit (LString "Bar"))))
(DTypeSig false "identTypeFooBuiltin" (TyCon "Ident"))
(DFunDef false "identTypeFooBuiltin" () (EApp (EApp (EVar "identBuiltinFixture") (EVar "NsType")) (ELit (LString "Foo"))))
(DTypeSig false "identSizeIn" (TyFun (TyCon "Ns") (TyCon "Ident")))
(DFunDef false "identSizeIn" ((PVar "ns")) (EApp (EApp (EApp (EVar "identIn") (EVar "ns")) (ELit (LString "m"))) (ELit (LString "size"))))
(DTypeSig false "allNsIdents" (TyApp (TyCon "List") (TyCon "Ident")))
(DFunDef false "allNsIdents" () (EApp (EApp (EVar "map") (EVar "identSizeIn")) (EListLit (EVar "NsType") (EVar "NsIface") (EVar "NsMethod") (EVar "NsCtor") (EVar "NsField") (EVar "NsValue") (EVar "NsEffect"))))
(DTypeSig false "identShiftA" (TyCon "Ident"))
(DFunDef false "identShiftA" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "ab"))) (ELit (LString "c"))))
(DTypeSig false "identShiftB" (TyCon "Ident"))
(DFunDef false "identShiftB" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "a"))) (ELit (LString "bc"))))
(DTypeSig false "regBothNs" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regBothNs" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identIfaceFooM")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "regBothOrigin" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regBothOrigin" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooN")) (ELit (LInt 20))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 10))) (EVar "regEmpty"))))
(DTypeSig false "regOriginKinds" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regOriginKinds" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooBuiltin")) (ELit (LInt 3))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "regBothNames" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regBothNames" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeBarM")) (ELit (LInt 200))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 100))) (EVar "regEmpty"))))
(DTypeSig false "regShift" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regShift" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identShiftB")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identShiftA")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "identIfaceIxM" (TyCon "Ident"))
(DFunDef false "identIfaceIxM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsIface")) (ELit (LString "m"))) (ELit (LString "Ix"))))
(DTypeSig false "identTypeIntM" (TyCon "Ident"))
(DFunDef false "identTypeIntM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "m"))) (ELit (LString "Int"))))
(DTypeSig false "keyIxIntUndet" (TyCon "RegKey"))
(DFunDef false "keyIxIntUndet" () (EApp (EApp (EVar "regKeyNAt") (EListLit (EVar "identIfaceIxM") (EVar "identTypeIntM"))) (EListLit (ELit (LInt 2)) (ELit (LInt 0)))))
(DTypeSig false "keyIxUndetInt" (TyCon "RegKey"))
(DFunDef false "keyIxUndetInt" () (EApp (EApp (EVar "regKeyNAt") (EListLit (EVar "identIfaceIxM") (EVar "identTypeIntM"))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))
(DTypeSig false "keyIxPresentOnly" (TyCon "RegKey"))
(DFunDef false "keyIxPresentOnly" () (EApp (EVar "regKeyN") (EListLit (EVar "identIfaceIxM") (EVar "identTypeIntM"))))
(DTypeSig false "regIxUndet" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regIxUndet" () (EApp (EApp (EApp (EVar "regInsertK") (EVar "keyIxUndetInt")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsertK") (EVar "keyIxIntUndet")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "regAllNs" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regAllNs" () (EApp (EVar "regFromEntries") (EApp (EApp (EVar "zipNsValues") (EVar "allNsIdents")) (ELit (LInt 1)))))
(DTypeSig false "zipNsValues" (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyCon "Int"))))))
(DFunDef false "zipNsValues" ((PList) PWild) (EListLit))
(DFunDef false "zipNsValues" ((PCons (PVar "i") (PVar "rest")) (PVar "n")) (EBinOp "::" (ETuple (EApp (EVar "regKeyOf") (EVar "i")) (EVar "n")) (EApp (EApp (EVar "zipNsValues") (EVar "rest")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "regSlots" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regSlots" () (EApp (EApp (EApp (EVar "regInsertK") (EApp (EApp (EVar "regKeyAt") (EVar "identIfaceFooM")) (ELit (LInt 1)))) (ELit (LInt 11))) (EApp (EApp (EApp (EVar "regInsertK") (EApp (EApp (EVar "regKeyAt") (EVar "identIfaceFooM")) (ELit (LInt 0)))) (ELit (LInt 10))) (EVar "regEmpty"))))
(DTypeSig false "regPairs" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regPairs" () (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "regKeyN") (EListLit (EVar "identIfaceFooM") (EVar "identTypeBarM")))) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "regKeyN") (EListLit (EVar "identIfaceFooM") (EVar "identTypeFooM")))) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "mregOrderA" (TyApp (TyCon "MultiRegistry") (TyCon "Int")))
(DFunDef false "mregOrderA" () (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 1))) (EVar "mregEmpty"))))
(DTypeSig false "mregOrderB" (TyApp (TyCon "MultiRegistry") (TyCon "Int")))
(DFunDef false "mregOrderB" () (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 2))) (EVar "mregEmpty"))))
(DTypeSig false "tabA" (TyCon "TabKey"))
(DFunDef false "tabA" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EApp (EVar "OriginModule") (ELit (LString "apub")))) (ELit (LString "Box"))))
(DTypeSig false "tabZ" (TyCon "TabKey"))
(DFunDef false "tabZ" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EApp (EVar "OriginModule") (ELit (LString "zopapub")))) (ELit (LString "Box"))))
(DTypeSig false "tabU" (TyCon "TabKey"))
(DFunDef false "tabU" () (EApp (EApp (EVar "TkBare") (EVar "NsType")) (ELit (LString "Box"))))
(DTypeSig false "tabIfaceA" (TyCon "TabKey"))
(DFunDef false "tabIfaceA" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EApp (EVar "OriginModule") (ELit (LString "apub")))) (ELit (LString "Box"))))
(DTypeSig false "tabTable" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "Int"))))
(DFunDef false "tabTable" () (EListLit (ETuple (EVar "tabZ") (ELit (LInt 2))) (ETuple (EVar "tabA") (ELit (LInt 1)))))
(DTypeSig false "ifaceG" (TyCon "TabKey"))
(DFunDef false "ifaceG" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EApp (EVar "OriginModule") (ELit (LString "gmod")))) (ELit (LString "Same"))))
(DTypeSig false "ifaceP" (TyCon "TabKey"))
(DFunDef false "ifaceP" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EApp (EVar "OriginModule") (ELit (LString "pmod")))) (ELit (LString "Same"))))
(DTypeSig false "ifaceU" (TyCon "TabKey"))
(DFunDef false "ifaceU" () (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (ELit (LString "Same"))))
(DTypeSig false "slotGA" (TyCon "RegKey"))
(DFunDef false "slotGA" () (EApp (EApp (EVar "regKeyTabAt") (EVar "ifaceG")) (ELit (LInt 0))))
(DTypeSig false "slotPA" (TyCon "RegKey"))
(DFunDef false "slotPA" () (EApp (EApp (EVar "regKeyTabAt") (EVar "ifaceP")) (ELit (LInt 0))))
(DTypeSig false "slotUA" (TyCon "RegKey"))
(DFunDef false "slotUA" () (EApp (EApp (EVar "regKeyTabAt") (EVar "ifaceU")) (ELit (LInt 0))))
(DTypeSig false "slotTable" (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyCon "Int"))))
(DFunDef false "slotTable" () (EListLit (ETuple (EVar "slotGA") (ELit (LInt 2))) (ETuple (EVar "slotPA") (ELit (LInt 1)))))
(DTypeSig false "headA" (TyCon "HeadKey"))
(DFunDef false "headA" () (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "apub")))) (ELit (LString "Box"))))
(DTypeSig false "headZ" (TyCon "HeadKey"))
(DFunDef false "headZ" () (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "zopapub")))) (ELit (LString "Box"))))
(DTypeSig false "headU" (TyCon "HeadKey"))
(DFunDef false "headU" () (EApp (EVar "HkDecl") (EApp (EApp (EVar "TkBare") (EVar "NsType")) (ELit (LString "Box")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ns" true) (mem "Ident" true) (mem "IdentOrigin" false) (mem "TyConOrigin" true) (mem "identOriginOf" false) (mem "identOriginFold" false) (mem "identOriginBuiltin" false) (mem "mkIdent" false) (mem "TabKey" true) (mem "tabKeyOf" false) (mem "tabKeyName" false) (mem "tabKeyEq" false) (mem "lookupTab" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "lenKey4" false) (mem "listLen" false) (mem "joinWith" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "get" false) (mem "insert" false) (mem "delete" false) (mem "mapWithKey" false) (mem "values" false))))
(DUse false (UseAlias ("map") "Map"))
(DTypeSig false "nsTag" (TyFun (TyCon "Ns") (TyCon "String")))
(DFunDef false "nsTag" ((PCon "NsType")) (ELit (LString "type")))
(DFunDef false "nsTag" ((PCon "NsIface")) (ELit (LString "iface")))
(DFunDef false "nsTag" ((PCon "NsMethod")) (ELit (LString "method")))
(DFunDef false "nsTag" ((PCon "NsCtor")) (ELit (LString "ctor")))
(DFunDef false "nsTag" ((PCon "NsField")) (ELit (LString "field")))
(DFunDef false "nsTag" ((PCon "NsValue")) (ELit (LString "value")))
(DFunDef false "nsTag" ((PCon "NsEffect")) (ELit (LString "effect")))
(DTypeSig false "originTag" (TyFun (TyCon "IdentOrigin") (TyCon "String")))
(DFunDef false "originTag" ((PVar "origin")) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString "builtin"))) (ELam (PWild) (ELit (LString "module")))) (EVar "origin")))
(DTypeSig false "originModuleOf" (TyFun (TyCon "IdentOrigin") (TyCon "String")))
(DFunDef false "originModuleOf" ((PVar "origin")) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString ""))) (ELam ((PVar "m")) (EVar "m"))) (EVar "origin")))
(DTypeSig true "identKey" (TyFun (TyCon "Ident") (TyCon "String")))
(DFunDef false "identKey" ((PCon "Ident" (PVar "ns") (PVar "origin") (PVar "name"))) (EApp (EApp (EApp (EApp (EVar "lenKey4") (EApp (EVar "nsTag") (EVar "ns"))) (EApp (EVar "originTag") (EVar "origin"))) (EApp (EVar "originModuleOf") (EVar "origin"))) (EVar "name")))
(DTypeSig false "tabKeyRender" (TyFun (TyCon "TabKey") (TyCon "String")))
(DFunDef false "tabKeyRender" ((PCon "TkIdent" (PVar "ident"))) (EApp (EVar "identKey") (EVar "ident")))
(DFunDef false "tabKeyRender" ((PCon "TkBare" (PVar "ns") (PVar "name"))) (EApp (EApp (EApp (EApp (EVar "lenKey4") (EApp (EVar "nsTag") (EVar "ns"))) (ELit (LString "bare"))) (ELit (LString ""))) (EVar "name")))
(DTypeSig true "tabKeys" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "String")))
(DFunDef false "tabKeys" ((PVar "keys")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "tabKeyRender")) (EVar "keys"))))
(DTypeSig false "ordKey" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "ordKey" ((PVar "n")) (EApp (EVar "lenKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))
(DData Public "RegKey" () ((variant "RegKey" (ConPos (TyApp (TyCon "List") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "RegKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegKey" (PVar "$der$a0") (PVar "$der$a1")) (PCon "RegKey" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "RegKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegKey" (PVar "$der$a0") (PVar "$der$a1")) (PCon "RegKey" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "RegKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegKey" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RegKey ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig false "regKeyOf" (TyFun (TyCon "Ident") (TyCon "RegKey")))
(DFunDef false "regKeyOf" ((PVar "ident")) (EApp (EApp (EVar "RegKey") (EListLit (EApp (EVar "TkIdent") (EVar "ident")))) (EListLit)))
(DTypeSig false "regKeyN" (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyCon "RegKey")))
(DFunDef false "regKeyN" ((PVar "idents")) (EApp (EApp (EVar "RegKey") (EApp (EApp (EMethodRef "map") (EVar "TkIdent")) (EVar "idents"))) (EListLit)))
(DTypeSig false "regKeyAt" (TyFun (TyCon "Ident") (TyFun (TyCon "Int") (TyCon "RegKey"))))
(DFunDef false "regKeyAt" ((PVar "ident") (PVar "slot")) (EApp (EApp (EVar "RegKey") (EListLit (EApp (EVar "TkIdent") (EVar "ident")))) (EListLit (EVar "slot"))))
(DTypeSig false "regKeyNAt" (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "RegKey"))))
(DFunDef false "regKeyNAt" ((PVar "idents") (PVar "ords")) (EApp (EApp (EVar "RegKey") (EApp (EApp (EMethodRef "map") (EVar "TkIdent")) (EVar "idents"))) (EVar "ords")))
(DTypeSig true "regKeyOfTab" (TyFun (TyCon "TabKey") (TyCon "RegKey")))
(DFunDef false "regKeyOfTab" ((PVar "key")) (EApp (EApp (EVar "RegKey") (EListLit (EVar "key"))) (EListLit)))
(DTypeSig false "regKeyTabAt" (TyFun (TyCon "TabKey") (TyFun (TyCon "Int") (TyCon "RegKey"))))
(DFunDef false "regKeyTabAt" ((PVar "key") (PVar "slot")) (EApp (EApp (EVar "RegKey") (EListLit (EVar "key"))) (EListLit (EVar "slot"))))
(DTypeSig true "regKeyNTab" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "RegKey")))
(DFunDef false "regKeyNTab" ((PVar "keys")) (EApp (EApp (EVar "RegKey") (EVar "keys")) (EListLit)))
(DTypeSig true "regKeyNTabAt" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "RegKey"))))
(DFunDef false "regKeyNTabAt" ((PVar "keys") (PVar "ords")) (EApp (EApp (EVar "RegKey") (EVar "keys")) (EVar "ords")))
(DTypeSig true "regKeyOrdinals" (TyFun (TyCon "RegKey") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "regKeyOrdinals" ((PCon "RegKey" PWild (PVar "ords"))) (EVar "ords"))
(DTypeSig true "regKeyRender" (TyFun (TyCon "RegKey") (TyCon "String")))
(DFunDef false "regKeyRender" ((PCon "RegKey" (PVar "keys") (PVar "ords"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "lenKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "listLen") (EVar "keys")))) (ELit (LString "")))) (EApp (EVar "tabKeys") (EVar "keys"))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "ordKey")) (EVar "ords")))))
(DTypeAlias false "Buckets" ("a") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DTypeSig false "hashStep" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "hashStep" ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "bitAnd") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 31))) (EVar "x"))) (ELit (LInt 70368744177663))))
(DTypeSig false "nsOrdinal" (TyFun (TyCon "Ns") (TyCon "Int")))
(DFunDef false "nsOrdinal" ((PCon "NsType")) (ELit (LInt 1)))
(DFunDef false "nsOrdinal" ((PCon "NsIface")) (ELit (LInt 2)))
(DFunDef false "nsOrdinal" ((PCon "NsMethod")) (ELit (LInt 3)))
(DFunDef false "nsOrdinal" ((PCon "NsCtor")) (ELit (LInt 4)))
(DFunDef false "nsOrdinal" ((PCon "NsField")) (ELit (LInt 5)))
(DFunDef false "nsOrdinal" ((PCon "NsValue")) (ELit (LInt 6)))
(DFunDef false "nsOrdinal" ((PCon "NsEffect")) (ELit (LInt 7)))
(DTypeSig false "tabKeyHash" (TyFun (TyCon "TabKey") (TyCon "Int")))
(DFunDef false "tabKeyHash" ((PCon "TkIdent" (PCon "Ident" (PVar "ns") (PVar "origin") (PVar "name")))) (EApp (EApp (EVar "hashStep") (EApp (EApp (EVar "hashStep") (EApp (EVar "hashString") (EVar "name"))) (EApp (EVar "nsOrdinal") (EVar "ns")))) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LInt 0))) (ELam ((PVar "mid")) (EApp (EVar "hashString") (EVar "mid")))) (EVar "origin"))))
(DFunDef false "tabKeyHash" ((PCon "TkBare" (PVar "ns") (PVar "name"))) (EApp (EApp (EVar "hashStep") (EApp (EVar "hashString") (EVar "name"))) (EBinOp "+" (EApp (EVar "nsOrdinal") (EVar "ns")) (ELit (LInt 8)))))
(DTypeSig false "regKeyHash" (TyFun (TyCon "RegKey") (TyCon "Int")))
(DFunDef false "regKeyHash" ((PCon "RegKey" (PVar "keys") (PVar "ords"))) (EApp (EApp (EVar "ordinalsHash") (EVar "ords")) (EApp (EApp (EVar "tabKeysHash") (EVar "keys")) (ELit (LInt 0)))))
(DTypeSig false "tabKeysHash" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "tabKeysHash" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "tabKeysHash" ((PCons (PVar "k") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "tabKeysHash") (EVar "rest")) (EApp (EApp (EVar "hashStep") (EVar "acc")) (EApp (EVar "tabKeyHash") (EVar "k")))))
(DTypeSig false "ordinalsHash" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "ordinalsHash" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ordinalsHash" ((PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ordinalsHash") (EVar "rest")) (EApp (EApp (EVar "hashStep") (EVar "acc")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "bucketsGet" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "bucketsGet" ((PVar "k") (PVar "table")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EApp (EVar "regKeyHash") (EVar "k"))) (EVar "table"))) (ELam ((PVar "bucket")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "bucket")))))
(DTypeSig false "bucketsUpdate" (TyFun (TyCon "RegKey") (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "a")) (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Buckets") (TyVar "a"))))))
(DFunDef false "bucketsUpdate" ((PVar "k") (PVar "f") (PVar "table")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (clause ((PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EApp (EVar "f") (EApp (EVar "Some") (EVar "v")))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "regKeyHash") (EVar "k"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "h")) (EVar "table")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EApp (EVar "go") (EVar "bucket"))) (EVar "table"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (EVar "table"))))))))
(DTypeSig false "bucketsDelete" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Buckets") (TyVar "a")))))
(DFunDef false "bucketsDelete" ((PVar "k") (PVar "table")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "regKeyHash") (EVar "k"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "h")) (EVar "table")) (arm (PCon "None") () (EVar "table")) (arm (PCon "Some" (PVar "bucket")) () (EMatch (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "k2") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2"))))) (EVar "bucket")) (arm (PList) () (EApp (EApp (EVar "delete") (EVar "h")) (EVar "table"))) (arm (PVar "kept") () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EVar "kept")) (EVar "table")))))))))
(DTypeSig false "bucketsUnordered" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DFunDef false "bucketsUnordered" ((PVar "table")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "values") (EVar "table"))))
(DTypeSig false "bucketsEntries" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DFunDef false "bucketsEntries" ((PVar "table")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "bucketsUnordered") (EVar "table"))))
(DTypeSig false "bucketsSize" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyCon "Int")))
(DFunDef false "bucketsSize" ((PVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "bucket")) (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EVar "bucket"))))) (ELit (LInt 0))) (EApp (EVar "values") (EVar "table"))))
(DData Public "Registry" ("v") ((variant "Registry" (ConPos (TyApp (TyCon "Buckets") (TyVar "v"))))) ())
(DTypeSig true "regEmpty" (TyApp (TyCon "Registry") (TyVar "v")))
(DFunDef false "regEmpty" () (EApp (EVar "Registry") (EVar "Map.empty")))
(DTypeSig true "regLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "regLookupK" ((PVar "k") (PCon "Registry" (PVar "m"))) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m")))
(DTypeSig true "regLookup" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "regLookup" ((PVar "ident") (PVar "r")) (EApp (EApp (EVar "regLookupK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "r")))
(DTypeSig true "regInsertCheckedK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyTuple (TyApp (TyCon "Registry") (TyVar "v")) (TyCon "Bool"))))))
(DFunDef false "regInsertCheckedK" ((PVar "k") (PVar "v") (PCon "Registry" (PVar "m"))) (ETuple (EApp (EVar "Registry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (EVar "v"))) (EVar "m"))) (EApp (EVar "isSome") (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m")))))
(DTypeSig true "regInsertK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v"))))))
(DFunDef false "regInsertK" ((PVar "k") (PVar "v") (PCon "Registry" (PVar "m"))) (EApp (EVar "Registry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (EVar "v"))) (EVar "m"))))
(DTypeSig false "regInsert" (TyFun (TyCon "Ident") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v"))))))
(DFunDef false "regInsert" ((PVar "ident") (PVar "v") (PVar "r")) (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "v")) (EVar "r")))
(DTypeSig true "regDeleteK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regDeleteK" ((PVar "k") (PCon "Registry" (PVar "m"))) (EApp (EVar "Registry") (EApp (EApp (EVar "bucketsDelete") (EVar "k")) (EVar "m"))))
(DTypeSig false "regDelete" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regDelete" ((PVar "ident") (PVar "r")) (EApp (EApp (EVar "regDeleteK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "r")))
(DTypeSig false "regEntries" (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v")))))
(DFunDef false "regEntries" ((PCon "Registry" (PVar "m"))) (EApp (EVar "bucketsEntries") (EVar "m")))
(DTypeSig true "regSize" (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyCon "Int")))
(DFunDef false "regSize" ((PCon "Registry" (PVar "m"))) (EApp (EVar "bucketsSize") (EVar "m")))
(DTypeSig true "regFilter" (TyFun (TyFun (TyTuple (TyCon "RegKey") (TyVar "v")) (TyCon "Bool")) (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regFilter" ((PVar "p") (PCon "Registry" (PVar "m"))) (EApp (EVar "regFromEntries") (EApp (EApp (EVar "filterList") (EVar "p")) (EApp (EVar "bucketsUnordered") (EVar "m")))))
(DTypeSig true "regFromEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyApp (TyCon "Registry") (TyVar "v"))))
(DFunDef false "regFromEntries" ((PVar "entries")) (EApp (EApp (EVar "regFromEntriesGo") (EVar "entries")) (EVar "regEmpty")))
(DTypeSig false "regFromEntriesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regFromEntriesGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "regFromEntriesGo" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "regFromEntriesGo") (EVar "rest")) (EApp (EApp (EApp (EVar "regInsertK") (EVar "k")) (EVar "v")) (EVar "acc"))))
(DTypeSig true "regMerge" (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v")))))
(DFunDef false "regMerge" ((PVar "older") (PCon "Registry" (PVar "newer"))) (EApp (EApp (EVar "regFromEntriesGo") (EApp (EVar "bucketsUnordered") (EVar "newer"))) (EVar "older")))
(DData Public "MultiRegistry" ("v") ((variant "MultiRegistry" (ConPos (TyApp (TyCon "Buckets") (TyApp (TyCon "List") (TyVar "v")))))) ())
(DTypeSig true "mregEmpty" (TyApp (TyCon "MultiRegistry") (TyVar "v")))
(DFunDef false "mregEmpty" () (EApp (EVar "MultiRegistry") (EVar "Map.empty")))
(DTypeSig true "mregAddK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAddK" ((PVar "k") (PVar "v") (PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held"))))) (EVar "m"))))
(DTypeSig false "mregAdd" (TyFun (TyCon "Ident") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAdd" ((PVar "ident") (PVar "v") (PVar "mr")) (EApp (EApp (EApp (EVar "mregAddK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "v")) (EVar "mr")))
(DTypeSig true "mregAppendAll" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregAppendAll" ((PCon "MultiRegistry" (PVar "earlier")) (PCon "MultiRegistry" (PVar "later"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "earlier")) (EApp (EVar "MultiRegistry") (EVar "later")) (EIf (EVar "otherwise") (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "vs"))) (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held")) (EVar "vs")))) (EVar "m")))) (EVar "earlier")) (EApp (EVar "bucketsUnordered") (EVar "later")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mregLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "mregLookupK" ((PVar "k") (PCon "MultiRegistry" (PVar "m"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m"))))
(DTypeSig false "mregLookup" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "mregLookup" ((PVar "ident") (PVar "mr")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "mr")))
(DTypeSig false "mregEntries" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyApp (TyCon "List") (TyVar "v"))))))
(DFunDef false "mregEntries" ((PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "bucketsEntries") (EVar "m")))
(DTypeSig false "mregSize" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyCon "Int")))
(DFunDef false "mregSize" ((PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "bucketsSize") (EVar "m")))
(DTypeSig false "mregMerge" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregMerge" ((PVar "older") (PVar "newer")) (EApp (EApp (EVar "mregMergeGo") (EApp (EVar "mregEntries") (EVar "newer"))) (EVar "older")))
(DTypeSig false "mregMergeGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyApp (TyCon "List") (TyVar "v")))) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregMergeGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "mregMergeGo" ((PCons (PTuple (PVar "k") (PVar "vs")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "mregMergeGo") (EVar "rest")) (EApp (EApp (EApp (EVar "mregAddAll") (EVar "k")) (EVar "vs")) (EVar "acc"))))
(DTypeSig false "mregAddAll" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAddAll" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "mregAddAll" ((PVar "k") (PCons (PVar "v") (PVar "vs")) (PVar "acc")) (EApp (EApp (EApp (EVar "mregAddAll") (EVar "k")) (EVar "vs")) (EApp (EApp (EApp (EVar "mregAddK") (EVar "k")) (EVar "v")) (EVar "acc"))))
(DData Abstract "SetRegistry" () ((variant "SetRegistry" (ConPos (TyApp (TyCon "Buckets") (TyCon "Unit"))))) ())
(DTypeSig false "sregEmpty" (TyCon "SetRegistry"))
(DFunDef false "sregEmpty" () (EApp (EVar "SetRegistry") (EVar "Map.empty")))
(DTypeSig false "sregAddK" (TyFun (TyCon "RegKey") (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregAddK" ((PVar "k") (PCon "SetRegistry" (PVar "m"))) (EApp (EVar "SetRegistry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (ELit LUnit))) (EVar "m"))))
(DTypeSig false "sregAdd" (TyFun (TyCon "Ident") (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregAdd" ((PVar "ident") (PVar "s")) (EApp (EApp (EVar "sregAddK") (EApp (EVar "regKeyOf") (EVar "ident"))) (EVar "s")))
(DTypeSig false "sregSize" (TyFun (TyCon "SetRegistry") (TyCon "Int")))
(DFunDef false "sregSize" ((PCon "SetRegistry" (PVar "m"))) (EApp (EVar "bucketsSize") (EVar "m")))
(DTypeSig false "sregKeys" (TyFun (TyCon "SetRegistry") (TyApp (TyCon "List") (TyCon "RegKey"))))
(DFunDef false "sregKeys" ((PCon "SetRegistry" (PVar "m"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "bucketsEntries") (EVar "m"))))
(DTypeSig true "sregMerge" (TyFun (TyCon "SetRegistry") (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregMerge" ((PVar "older") (PVar "newer")) (EApp (EApp (EVar "sregMergeGo") (EApp (EVar "sregKeys") (EVar "newer"))) (EVar "older")))
(DTypeSig false "sregMergeGo" (TyFun (TyApp (TyCon "List") (TyCon "RegKey")) (TyFun (TyCon "SetRegistry") (TyCon "SetRegistry"))))
(DFunDef false "sregMergeGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "sregMergeGo" ((PCons (PVar "k") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "sregMergeGo") (EVar "rest")) (EApp (EApp (EVar "sregAddK") (EVar "k")) (EVar "acc"))))
(DData Abstract "SpellingPop" ("a") ((variant "SpellingPop" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")))) (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "spEmpty" (TyApp (TyCon "SpellingPop") (TyVar "a")))
(DFunDef false "spEmpty" () (EApp (EApp (EApp (EVar "SpellingPop") (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)))
(DTypeSig true "spFromProjections" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "SpellingPop") (TyVar "a"))))))
(DFunDef false "spFromProjections" ((PVar "rows") (PVar "floor") (PVar "collided")) (EApp (EApp (EApp (EVar "SpellingPop") (EVar "rows")) (EVar "floor")) (EVar "collided")))
(DTypeSig true "spInsert" (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "a"))))))))
(DFunDef false "spInsert" ((PCon "None") (PVar "spelling") PWild (PVar "payload") (PCon "SpellingPop" (PVar "rows") (PVar "floor") (PVar "collided"))) (EApp (EApp (EApp (EVar "SpellingPop") (EVar "rows")) (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "payload")) (EVar "floor"))) (EVar "collided")))
(DFunDef false "spInsert" ((PCon "Some" (PVar "ident")) (PVar "spelling") (PVar "owner") (PVar "payload") (PCon "SpellingPop" (PVar "rows") (PVar "floor") (PVar "collided"))) (EBlock (DoLet false false (PVar "prior") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EVar "rows")))) (DoLet false false (PVar "next") (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EBinOp "/=" (EApp (EVar "spRowIdent") (EVar "row")) (EVar "ident")))) (EVar "prior")) (EListLit (ETuple (EVar "ident") (EVar "owner") (EVar "payload"))))) (DoLet false false (PVar "collided2") (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "next")) (ELit (LInt 2))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "spelling")) (EVar "collided")))) (EBinOp "::" (EVar "spelling") (EVar "collided")) (EVar "collided"))) (DoExpr (EApp (EApp (EApp (EVar "SpellingPop") (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "next")) (EVar "rows"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "payload")) (EVar "floor"))) (EVar "collided2")))))
(DTypeSig false "spRowIdent" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")) (TyCon "Ident")))
(DFunDef false "spRowIdent" ((PTuple (PVar "ident") PWild PWild)) (EVar "ident"))
(DTypeSig true "spRows" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a"))))))
(DFunDef false "spRows" ((PCon "SpellingPop" (PVar "rows") PWild PWild)) (EVar "rows"))
(DTypeSig true "spFloor" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "spFloor" ((PCon "SpellingPop" PWild (PVar "floor") PWild)) (EVar "floor"))
(DTypeSig true "spCollided" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spCollided" ((PCon "SpellingPop" PWild PWild (PVar "collided"))) (EVar "collided"))
(DTypeSig true "spMap" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "b")))))
(DFunDef false "spMap" ((PVar "f") (PCon "SpellingPop" (PVar "rows") (PVar "floor") (PVar "collided"))) (EApp (EApp (EApp (EVar "SpellingPop") (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "cands")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EApp (EVar "spMapRow") (EVar "f")) (EVar "row")))) (EVar "cands")))) (EVar "rows"))) (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "payload")) (EApp (EVar "f") (EVar "payload")))) (EVar "floor"))) (EVar "collided")))
(DTypeSig false "spMapRow" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")) (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "b")))))
(DFunDef false "spMapRow" ((PVar "f") (PTuple (PVar "ident") (PVar "owner") (PVar "payload"))) (ETuple (EVar "ident") (EVar "owner") (EApp (EVar "f") (EVar "payload"))))
(DTypeSig true "spCandsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a"))))))
(DFunDef false "spCandsOf" ((PVar "spelling") (PVar "pop")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EApp (EVar "spRows") (EVar "pop")))))
(DTypeSig true "spLookupIdent" (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "spLookupIdent" ((PVar "ident") (PVar "spelling") (PVar "pop")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple PWild PWild (PVar "payload")) () (EVar "payload"))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "spRowIdent") (EVar "row")) (EVar "ident")))) (EApp (EApp (EVar "spCandsOf") (EVar "spelling")) (EVar "pop")))))
(DTypeSig true "spLookup" (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "spLookup" ((PCon "Some" (PVar "ident")) (PVar "spelling") (PVar "pop")) (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "spelling")) (EVar "pop")))
(DFunDef false "spLookup" ((PCon "None") (PVar "spelling") (PVar "pop")) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EApp (EVar "spFloor") (EVar "pop"))))
(DTypeSig true "spPayloads" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "spPayloads" ((PVar "pop")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "spelling") (PVar "payload"))) (EMatch (EApp (EApp (EVar "spCandsOf") (EVar "spelling")) (EVar "pop")) (arm (PList) () (EListLit (EVar "payload"))) (arm (PVar "cands") () (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild PWild (PVar "p"))) (EVar "p"))) (EVar "cands")))))) (EApp (EVar "entries") (EApp (EVar "spFloor") (EVar "pop")))))
(DTypeSig false "regKeyEq" (TyFun (TyCon "RegKey") (TyFun (TyCon "RegKey") (TyCon "Bool"))))
(DFunDef false "regKeyEq" ((PCon "RegKey" (PVar "k1") (PVar "o1")) (PCon "RegKey" (PVar "k2") (PVar "o2"))) (EBinOp "&&" (EApp (EApp (EVar "intsEq") (EVar "o1")) (EVar "o2")) (EApp (EApp (EVar "tabKeysEq") (EVar "k1")) (EVar "k2"))))
(DTypeSig false "intsEq" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "intsEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "intsEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EApp (EVar "intsEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "intsEq" (PWild PWild) (EVar "False"))
(DTypeSig false "tabKeysEq" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "tabKeysEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "tabKeysEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "tabKeyEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "tabKeysEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "tabKeysEq" (PWild PWild) (EVar "False"))
(DTypeSig true "lookupReg" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "lookupReg" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupReg" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "rest"))))
(DData Public "HeadKey" () ((variant "HkDecl" (ConPos (TyCon "TabKey"))) (variant "HkRigid" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "HeadKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "HeadKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "HeadKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HkDecl" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkDecl ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HkRigid" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkRigid ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "headKeyOfCon" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "HeadKey"))))
(DFunDef false "headKeyOfCon" ((PVar "origin") (PVar "name")) (EApp (EVar "HkDecl") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "name"))))
(DTypeSig true "headKeyName" (TyFun (TyCon "HeadKey") (TyCon "String")))
(DFunDef false "headKeyName" ((PCon "HkDecl" (PVar "k"))) (EApp (EVar "tabKeyName") (EVar "k")))
(DFunDef false "headKeyName" ((PCon "HkRigid" (PVar "name"))) (EVar "name"))
(DTypeSig true "headKeyTag" (TyFun (TyCon "HeadKey") (TyCon "String")))
(DFunDef false "headKeyTag" ((PCon "HkDecl" (PCon "TkIdent" (PCon "Ident" PWild (PVar "origin") (PVar "name"))))) (EApp (EApp (EApp (EVar "identOriginFold") (EVar "name")) (ELam ((PVar "m")) (EApp (EApp (EVar "typeTagOf") (EApp (EVar "OriginModule") (EVar "m"))) (EVar "name")))) (EVar "origin")))
(DFunDef false "headKeyTag" ((PCon "HkDecl" (PVar "k"))) (EApp (EVar "tabKeyName") (EVar "k")))
(DFunDef false "headKeyTag" ((PCon "HkRigid" (PVar "name"))) (EVar "name"))
(DTypeSig true "headKeyDecl" (TyFun (TyCon "HeadKey") (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "headKeyDecl" ((PCon "HkDecl" (PVar "key"))) (EApp (EVar "Some") (EVar "key")))
(DFunDef false "headKeyDecl" ((PCon "HkRigid" PWild)) (EVar "None"))
(DTypeSig true "headKeyIdent" (TyFun (TyCon "HeadKey") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "headKeyIdent" ((PCon "HkDecl" (PCon "TkIdent" (PVar "ident")))) (EApp (EVar "Some") (EVar "ident")))
(DFunDef false "headKeyIdent" ((PCon "HkDecl" (PCon "TkBare" PWild PWild))) (EVar "None"))
(DFunDef false "headKeyIdent" ((PCon "HkRigid" PWild)) (EVar "None"))
(DTypeSig true "headBucketKey" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "RegKey"))))
(DFunDef false "headBucketKey" ((PCon "None")) (EApp (EVar "Some") (EApp (EApp (EVar "RegKey") (EListLit)) (EListLit))))
(DFunDef false "headBucketKey" ((PCon "Some" (PCon "HkDecl" (PVar "key")))) (EApp (EVar "Some") (EApp (EVar "regKeyOfTab") (EVar "key"))))
(DFunDef false "headBucketKey" ((PCon "Some" (PCon "HkRigid" PWild))) (EVar "None"))
(DTypeSig false "identBuiltinFixture" (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyCon "Ident"))))
(DFunDef false "identBuiltinFixture" ((PVar "ns") (PVar "name")) (EApp (EApp (EApp (EVar "Ident") (EVar "ns")) (EVar "identOriginBuiltin")) (EVar "name")))
(DTypeSig false "identIn" (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Ident")))))
(DFunDef false "identIn" ((PVar "ns") (PVar "mid") (PVar "name")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "identBuiltinFixture") (EVar "ns")) (ELit (LString "__fixture_fallback__"))))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "mid"))) (EVar "name"))))
(DTypeSig false "identTypeFooM" (TyCon "Ident"))
(DFunDef false "identTypeFooM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "m"))) (ELit (LString "Foo"))))
(DTypeSig false "identIfaceFooM" (TyCon "Ident"))
(DFunDef false "identIfaceFooM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsIface")) (ELit (LString "m"))) (ELit (LString "Foo"))))
(DTypeSig false "identTypeFooN" (TyCon "Ident"))
(DFunDef false "identTypeFooN" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "n"))) (ELit (LString "Foo"))))
(DTypeSig false "identTypeBarM" (TyCon "Ident"))
(DFunDef false "identTypeBarM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "m"))) (ELit (LString "Bar"))))
(DTypeSig false "identTypeFooBuiltin" (TyCon "Ident"))
(DFunDef false "identTypeFooBuiltin" () (EApp (EApp (EVar "identBuiltinFixture") (EVar "NsType")) (ELit (LString "Foo"))))
(DTypeSig false "identSizeIn" (TyFun (TyCon "Ns") (TyCon "Ident")))
(DFunDef false "identSizeIn" ((PVar "ns")) (EApp (EApp (EApp (EVar "identIn") (EVar "ns")) (ELit (LString "m"))) (ELit (LString "size"))))
(DTypeSig false "allNsIdents" (TyApp (TyCon "List") (TyCon "Ident")))
(DFunDef false "allNsIdents" () (EApp (EApp (EMethodRef "map") (EVar "identSizeIn")) (EListLit (EVar "NsType") (EVar "NsIface") (EVar "NsMethod") (EVar "NsCtor") (EVar "NsField") (EVar "NsValue") (EVar "NsEffect"))))
(DTypeSig false "identShiftA" (TyCon "Ident"))
(DFunDef false "identShiftA" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "ab"))) (ELit (LString "c"))))
(DTypeSig false "identShiftB" (TyCon "Ident"))
(DFunDef false "identShiftB" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "a"))) (ELit (LString "bc"))))
(DTypeSig false "regBothNs" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regBothNs" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identIfaceFooM")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "regBothOrigin" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regBothOrigin" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooN")) (ELit (LInt 20))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 10))) (EVar "regEmpty"))))
(DTypeSig false "regOriginKinds" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regOriginKinds" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooBuiltin")) (ELit (LInt 3))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "regBothNames" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regBothNames" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeBarM")) (ELit (LInt 200))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identTypeFooM")) (ELit (LInt 100))) (EVar "regEmpty"))))
(DTypeSig false "regShift" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regShift" () (EApp (EApp (EApp (EVar "regInsert") (EVar "identShiftB")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsert") (EVar "identShiftA")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "identIfaceIxM" (TyCon "Ident"))
(DFunDef false "identIfaceIxM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsIface")) (ELit (LString "m"))) (ELit (LString "Ix"))))
(DTypeSig false "identTypeIntM" (TyCon "Ident"))
(DFunDef false "identTypeIntM" () (EApp (EApp (EApp (EVar "identIn") (EVar "NsType")) (ELit (LString "m"))) (ELit (LString "Int"))))
(DTypeSig false "keyIxIntUndet" (TyCon "RegKey"))
(DFunDef false "keyIxIntUndet" () (EApp (EApp (EVar "regKeyNAt") (EListLit (EVar "identIfaceIxM") (EVar "identTypeIntM"))) (EListLit (ELit (LInt 2)) (ELit (LInt 0)))))
(DTypeSig false "keyIxUndetInt" (TyCon "RegKey"))
(DFunDef false "keyIxUndetInt" () (EApp (EApp (EVar "regKeyNAt") (EListLit (EVar "identIfaceIxM") (EVar "identTypeIntM"))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))
(DTypeSig false "keyIxPresentOnly" (TyCon "RegKey"))
(DFunDef false "keyIxPresentOnly" () (EApp (EVar "regKeyN") (EListLit (EVar "identIfaceIxM") (EVar "identTypeIntM"))))
(DTypeSig false "regIxUndet" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regIxUndet" () (EApp (EApp (EApp (EVar "regInsertK") (EVar "keyIxUndetInt")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsertK") (EVar "keyIxIntUndet")) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "regAllNs" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regAllNs" () (EApp (EVar "regFromEntries") (EApp (EApp (EVar "zipNsValues") (EVar "allNsIdents")) (ELit (LInt 1)))))
(DTypeSig false "zipNsValues" (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyCon "Int"))))))
(DFunDef false "zipNsValues" ((PList) PWild) (EListLit))
(DFunDef false "zipNsValues" ((PCons (PVar "i") (PVar "rest")) (PVar "n")) (EBinOp "::" (ETuple (EApp (EVar "regKeyOf") (EVar "i")) (EVar "n")) (EApp (EApp (EVar "zipNsValues") (EVar "rest")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "regSlots" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regSlots" () (EApp (EApp (EApp (EVar "regInsertK") (EApp (EApp (EVar "regKeyAt") (EVar "identIfaceFooM")) (ELit (LInt 1)))) (ELit (LInt 11))) (EApp (EApp (EApp (EVar "regInsertK") (EApp (EApp (EVar "regKeyAt") (EVar "identIfaceFooM")) (ELit (LInt 0)))) (ELit (LInt 10))) (EVar "regEmpty"))))
(DTypeSig false "regPairs" (TyApp (TyCon "Registry") (TyCon "Int")))
(DFunDef false "regPairs" () (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "regKeyN") (EListLit (EVar "identIfaceFooM") (EVar "identTypeBarM")))) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "regKeyN") (EListLit (EVar "identIfaceFooM") (EVar "identTypeFooM")))) (ELit (LInt 1))) (EVar "regEmpty"))))
(DTypeSig false "mregOrderA" (TyApp (TyCon "MultiRegistry") (TyCon "Int")))
(DFunDef false "mregOrderA" () (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 1))) (EVar "mregEmpty"))))
(DTypeSig false "mregOrderB" (TyApp (TyCon "MultiRegistry") (TyCon "Int")))
(DFunDef false "mregOrderB" () (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "mregAdd") (EVar "identTypeFooM")) (ELit (LInt 2))) (EVar "mregEmpty"))))
(DTypeSig false "tabA" (TyCon "TabKey"))
(DFunDef false "tabA" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EApp (EVar "OriginModule") (ELit (LString "apub")))) (ELit (LString "Box"))))
(DTypeSig false "tabZ" (TyCon "TabKey"))
(DFunDef false "tabZ" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EApp (EVar "OriginModule") (ELit (LString "zopapub")))) (ELit (LString "Box"))))
(DTypeSig false "tabU" (TyCon "TabKey"))
(DFunDef false "tabU" () (EApp (EApp (EVar "TkBare") (EVar "NsType")) (ELit (LString "Box"))))
(DTypeSig false "tabIfaceA" (TyCon "TabKey"))
(DFunDef false "tabIfaceA" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EApp (EVar "OriginModule") (ELit (LString "apub")))) (ELit (LString "Box"))))
(DTypeSig false "tabTable" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "Int"))))
(DFunDef false "tabTable" () (EListLit (ETuple (EVar "tabZ") (ELit (LInt 2))) (ETuple (EVar "tabA") (ELit (LInt 1)))))
(DTypeSig false "ifaceG" (TyCon "TabKey"))
(DFunDef false "ifaceG" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EApp (EVar "OriginModule") (ELit (LString "gmod")))) (ELit (LString "Same"))))
(DTypeSig false "ifaceP" (TyCon "TabKey"))
(DFunDef false "ifaceP" () (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EApp (EVar "OriginModule") (ELit (LString "pmod")))) (ELit (LString "Same"))))
(DTypeSig false "ifaceU" (TyCon "TabKey"))
(DFunDef false "ifaceU" () (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (ELit (LString "Same"))))
(DTypeSig false "slotGA" (TyCon "RegKey"))
(DFunDef false "slotGA" () (EApp (EApp (EVar "regKeyTabAt") (EVar "ifaceG")) (ELit (LInt 0))))
(DTypeSig false "slotPA" (TyCon "RegKey"))
(DFunDef false "slotPA" () (EApp (EApp (EVar "regKeyTabAt") (EVar "ifaceP")) (ELit (LInt 0))))
(DTypeSig false "slotUA" (TyCon "RegKey"))
(DFunDef false "slotUA" () (EApp (EApp (EVar "regKeyTabAt") (EVar "ifaceU")) (ELit (LInt 0))))
(DTypeSig false "slotTable" (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyCon "Int"))))
(DFunDef false "slotTable" () (EListLit (ETuple (EVar "slotGA") (ELit (LInt 2))) (ETuple (EVar "slotPA") (ELit (LInt 1)))))
(DTypeSig false "headA" (TyCon "HeadKey"))
(DFunDef false "headA" () (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "apub")))) (ELit (LString "Box"))))
(DTypeSig false "headZ" (TyCon "HeadKey"))
(DFunDef false "headZ" () (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "zopapub")))) (ELit (LString "Box"))))
(DTypeSig false "headU" (TyCon "HeadKey"))
(DFunDef false "headU" () (EApp (EVar "HkDecl") (EApp (EApp (EVar "TkBare") (EVar "NsType")) (ELit (LString "Box")))))
