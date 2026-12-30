# META
source_lines=374
stages=DESUGAR,MARK
# SOURCE
-- Identity keys, and the tables the typechecker keys by them.
--
-- An `Ident` (`frontend/ast.mdk`) names one declaration by namespace, origin and
-- name.  This module adds what a table needs on top of it:
--   * `RegKey`: one key, or a tuple of keys, each a `TabKey`;
--   * `Registry`: a `RegKey` to one value, the last write winning;
--   * `MultiRegistry`: a `RegKey` to every value written under it;
--   * `SpellingPop`: declarations found by the spelling a reader arrives with;
--   * `HeadKey`: the head type constructor of a type, as a key.
--
-- `identKey` and `regKeyRender` give a key as text, for the tables that are keyed by
-- `String`.  Each field is written with its length in front (`lenKey`,
-- `support/util.mdk`), so no character of a name can move a boundary: `("ab", "c")` and
-- `("a", "bc")` render differently.  The text is opaque to consumers and nothing parses
-- it back.  `registry_test.mdk` alone reads its bytes, to pin the origin tag, which no
-- property of the keys can observe.
--
-- `TabKey` lives in `frontend/ast.mdk` because `frontend/exhaust.mdk` keys on it too, and
-- `frontend` may not import `types`.
import frontend.ast.{
  Ns(..), Ident(..), IdentOrigin, TyConOrigin(..), identOriginFold, TabKey(..),
  tabKeyOf, tabKeyName, tabKeyEq
}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.util.{lenKey, lenKey4, listLen, joinWith, filterList, contains}
import types.route_key.{typeTagOf}
import map.{Map, entries, get, insert, mapWithKey, values}

-- ── Keys as text ──────────────────────────────────────────────────────────

nsTag : Ns -> String
nsTag NsType = "type"
nsTag NsIface = "iface"
nsTag NsMethod = "method"
nsTag NsCtor = "ctor"
nsTag NsField = "field"
nsTag NsValue = "value"
nsTag NsEffect = "effect"

originTag : IdentOrigin -> String
originTag origin = identOriginFold "builtin" (_ => "module") origin

-- The builtin origin gives "", which no module id is (`mkIdent` refuses it).
originModuleOf : IdentOrigin -> String
originModuleOf origin = identOriginFold "" (m => m) origin

export
identKey : Ident -> String
identKey (Ident ns origin name) =
  lenKey4 (nsTag ns) (originTag origin) (originModuleOf origin) name

-- A key with no identity takes the origin tag "bare", which `originTag` never gives, so
-- it cannot equal a key that has one.
-- > tabKeyRender (TkBare NsType "Foo")
-- "4:type4:bare0:3:Foo"
tabKeyRender : TabKey -> String
tabKeyRender (TkIdent ident) = identKey ident
tabKeyRender (TkBare ns name) = lenKey4 (nsTag ns) "bare" "" name

-- ── RegKey ────────────────────────────────────────────────────────────────
-- The components are `TabKey`s and not `Ident`s: a program checked without a loader
-- gives its declarations no origin, and its tables still need keys for them.
--
-- A rigid type variable has no `TabKey`.  It is not a declaration and must not be given
-- an identity (`docs/spec/DICT-SEMANTICS.md` section 8, I6.1).
public export data RegKey = RegKey (List TabKey) deriving (Eq, Debug)

export
regKeyOfTab : TabKey -> RegKey
regKeyOfTab key = RegKey [key]

-- A tuple of keys, such as the (interface, receiver head) of an impl bucket.
export
regKeyNTab : List TabKey -> RegKey
regKeyNTab keys = RegKey keys

-- The number of keys comes first.  The text is written to interface files (`encodeInterface`),
-- so a change of it is a change of their format (`interfaceFormatVersion`).
export
regKeyRender : RegKey -> String
regKeyRender (RegKey keys) =
  lenKey "\{listLen keys}" ++ joinWith "" (map tabKeyRender keys)

regKeyEq : RegKey -> RegKey -> Bool
regKeyEq (RegKey k1) (RegKey k2) = tabKeysEq k1 k2

-- `tabKeyEq` compares names first, which decides sooner than the derived `Eq`.
tabKeysEq : List TabKey -> List TabKey -> Bool
tabKeysEq [] [] = True
tabKeysEq (a :: as2) (b :: bs) = tabKeyEq a b && tabKeysEq as2 bs
tabKeysEq _ _ = False

-- ── The table behind the registries ───────────────────────────────────────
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
regKeyHash (RegKey keys) = tabKeysHash keys 0

tabKeysHash : List TabKey -> Int -> Int
tabKeysHash [] acc = acc
tabKeysHash (k :: rest) acc = tabKeysHash rest (hashStep acc (tabKeyHash k))

bucketsGet : RegKey -> Buckets a -> Option a
bucketsGet k table = do
  bucket <- get (regKeyHash k) table
  lookupReg k bucket

lookupReg : RegKey -> List (RegKey, v) -> Option v
lookupReg _ [] = None
lookupReg k ((k2, v) :: rest) =
  if regKeyEq k k2 then Some v else lookupReg k rest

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

-- Every entry, in no order a caller may rely on.
bucketsUnordered : Buckets a -> List (RegKey, a)
bucketsUnordered table = flatMap identity (values table)

-- ── Registry: a key to one value, the last write winning ──────────────────
public export data Registry v = Registry (Buckets v)

export
regEmpty : Registry v
regEmpty = Registry Map.empty

-- Allocates nothing.
export
regLookupK : RegKey -> Registry v -> Option v
regLookupK k (Registry m) = bucketsGet k m

export
regInsertK : RegKey -> v -> Registry v -> Registry v
regInsertK k v (Registry m) = Registry (bucketsUpdate k (_ => v) m)

-- ── MultiRegistry: a key to every value written under it ──────────────────
-- No write replaces another, so the order of two writes under a key decides only the
-- order of `mregLookupK`'s answer.
public export data MultiRegistry v = MultiRegistry (Buckets (List v))

export
mregEmpty : MultiRegistry v
mregEmpty = MultiRegistry Map.empty

-- [v] goes in front of what [k] holds.
export
mregAddK : RegKey -> v -> MultiRegistry v -> MultiRegistry v
mregAddK k v (MultiRegistry m) =
  MultiRegistry (bucketsUpdate k (held => v :: optionOr [] held) m)

-- The values of [earlier], each bucket followed by the one of [later].  The order
-- matters to a reader that takes the first row that matches, as `findMatchingImplReqsU`
-- (`types/tc_solve_entail.mdk`) does over the rows with no head: a later row put in
-- front would change whose `requires` are discharged.
--
-- A batch, not one value: appending a value copies its bucket, so a bucket every row
-- lands in would cost the square of its rows.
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

-- ── HeadKey: the head type constructor of a type, as a key ────────────────
-- `headTyconMono` and `headTyconTy` (`types/tc_mono.mdk`) answer an `Option HeadKey`,
-- which keeps three facts apart:
--   * `None`: the type has no head, as a bare variable has none.  An arrow does have one
--     here, the synthetic `__fun__`, and effects and constraints around a type are
--     looked through.
--   * `HkDecl`: a declared or builtin type.  Its `TabKey` is a `TkBare` when the
--     declaration has no origin, which is a fact about how the program was loaded and
--     not about the type.
--   * `HkRigid`: a rigid type variable, by its name.  It is not a declaration (DICT
--     section 8, I6.1), and a `TkBare` would claim that it is one.
-- lint-disable-next-line rule-clone-type
public export data HeadKey =
  | HkDecl TabKey  -- always in the `NsType` namespace (`headKeyOfCon`)
  | HkRigid String
  deriving (Eq, Ord, Debug)

-- The head for a constructor of that origin and name.  The arguments are in the order of
-- `TCon`'s builders (`tconFrom`), so a swapped pair does not typecheck.
-- > headKeyOfCon OriginUnresolved "Box"
-- HkDecl (TkBare NsType "Box")
export
headKeyOfCon : TyConOrigin -> String -> HeadKey
headKeyOfCon origin name = HkDecl (tabKeyOf NsType origin name)

-- The word that dispatch files an impl under and reads a value's type as.  A type of a
-- module other than the prelude carries the module in it (`typeTagOf`), because two
-- modules may declare the same name.
export
headKeyTag : HeadKey -> String
headKeyTag (HkDecl (TkIdent (Ident _ origin name))) =
  identOriginFold name (m => typeTagOf (OriginModule m) name) origin
headKeyTag (HkDecl k) = tabKeyName k
headKeyTag (HkRigid name) = name

-- The declaration a head names, with or without an identity.
export
headKeyDecl : HeadKey -> Option TabKey
headKeyDecl (HkDecl key) = Some key
headKeyDecl (HkRigid _) = None

-- The identity a head carries, for a reader that selects a declaration's row by it.  A
-- head with none selects no row; falling back to its name would find another module's.
export
headKeyIdent : HeadKey -> Option Ident
headKeyIdent (HkDecl (TkIdent ident)) = Some ident
headKeyIdent (HkDecl (TkBare _ _)) = None
headKeyIdent (HkRigid _) = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ns" true) (mem "Ident" true) (mem "IdentOrigin" false) (mem "TyConOrigin" true) (mem "identOriginFold" false) (mem "TabKey" true) (mem "tabKeyOf" false) (mem "tabKeyName" false) (mem "tabKeyEq" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "lenKey4" false) (mem "listLen" false) (mem "joinWith" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "get" false) (mem "insert" false) (mem "mapWithKey" false) (mem "values" false))))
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
(DData Public "RegKey" () ((variant "RegKey" (ConPos (TyApp (TyCon "List") (TyCon "TabKey"))))) ())
(DImpl true "Eq" ((TyCon "RegKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegKey" (PVar "$der$a0")) (PCon "RegKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "RegKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegKey" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RegKey ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "regKeyOfTab" (TyFun (TyCon "TabKey") (TyCon "RegKey")))
(DFunDef false "regKeyOfTab" ((PVar "key")) (EApp (EVar "RegKey") (EListLit (EVar "key"))))
(DTypeSig true "regKeyNTab" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "RegKey")))
(DFunDef false "regKeyNTab" ((PVar "keys")) (EApp (EVar "RegKey") (EVar "keys")))
(DTypeSig true "regKeyRender" (TyFun (TyCon "RegKey") (TyCon "String")))
(DFunDef false "regKeyRender" ((PCon "RegKey" (PVar "keys"))) (EBinOp "++" (EApp (EVar "lenKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "listLen") (EVar "keys")))) (ELit (LString "")))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "tabKeyRender")) (EVar "keys")))))
(DTypeSig false "regKeyEq" (TyFun (TyCon "RegKey") (TyFun (TyCon "RegKey") (TyCon "Bool"))))
(DFunDef false "regKeyEq" ((PCon "RegKey" (PVar "k1")) (PCon "RegKey" (PVar "k2"))) (EApp (EApp (EVar "tabKeysEq") (EVar "k1")) (EVar "k2")))
(DTypeSig false "tabKeysEq" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "tabKeysEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "tabKeysEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "tabKeyEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "tabKeysEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "tabKeysEq" (PWild PWild) (EVar "False"))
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
(DFunDef false "regKeyHash" ((PCon "RegKey" (PVar "keys"))) (EApp (EApp (EVar "tabKeysHash") (EVar "keys")) (ELit (LInt 0))))
(DTypeSig false "tabKeysHash" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "tabKeysHash" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "tabKeysHash" ((PCons (PVar "k") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "tabKeysHash") (EVar "rest")) (EApp (EApp (EVar "hashStep") (EVar "acc")) (EApp (EVar "tabKeyHash") (EVar "k")))))
(DTypeSig false "bucketsGet" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "bucketsGet" ((PVar "k") (PVar "table")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EApp (EVar "regKeyHash") (EVar "k"))) (EVar "table"))) (ELam ((PVar "bucket")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "bucket")))))
(DTypeSig false "lookupReg" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "lookupReg" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupReg" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "rest"))))
(DTypeSig false "bucketsUpdate" (TyFun (TyCon "RegKey") (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "a")) (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Buckets") (TyVar "a"))))))
(DFunDef false "bucketsUpdate" ((PVar "k") (PVar "f") (PVar "table")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (clause ((PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EApp (EVar "f") (EApp (EVar "Some") (EVar "v")))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "regKeyHash") (EVar "k"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "h")) (EVar "table")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EApp (EVar "go") (EVar "bucket"))) (EVar "table"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (EVar "table"))))))))
(DTypeSig false "bucketsUnordered" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DFunDef false "bucketsUnordered" ((PVar "table")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "values") (EVar "table"))))
(DData Public "Registry" ("v") ((variant "Registry" (ConPos (TyApp (TyCon "Buckets") (TyVar "v"))))) ())
(DTypeSig true "regEmpty" (TyApp (TyCon "Registry") (TyVar "v")))
(DFunDef false "regEmpty" () (EApp (EVar "Registry") (EVar "Map.empty")))
(DTypeSig true "regLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "regLookupK" ((PVar "k") (PCon "Registry" (PVar "m"))) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m")))
(DTypeSig true "regInsertK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v"))))))
(DFunDef false "regInsertK" ((PVar "k") (PVar "v") (PCon "Registry" (PVar "m"))) (EApp (EVar "Registry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (EVar "v"))) (EVar "m"))))
(DData Public "MultiRegistry" ("v") ((variant "MultiRegistry" (ConPos (TyApp (TyCon "Buckets") (TyApp (TyCon "List") (TyVar "v")))))) ())
(DTypeSig true "mregEmpty" (TyApp (TyCon "MultiRegistry") (TyVar "v")))
(DFunDef false "mregEmpty" () (EApp (EVar "MultiRegistry") (EVar "Map.empty")))
(DTypeSig true "mregAddK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAddK" ((PVar "k") (PVar "v") (PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held"))))) (EVar "m"))))
(DTypeSig true "mregAppendAll" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregAppendAll" ((PCon "MultiRegistry" (PVar "earlier")) (PCon "MultiRegistry" (PVar "later"))) (EIf (EApp (EVar "isEmpty") (EVar "earlier")) (EApp (EVar "MultiRegistry") (EVar "later")) (EIf (EVar "otherwise") (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "vs"))) (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held")) (EVar "vs")))) (EVar "m")))) (EVar "earlier")) (EApp (EVar "bucketsUnordered") (EVar "later")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mregLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "mregLookupK" ((PVar "k") (PCon "MultiRegistry" (PVar "m"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m"))))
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
(DData Public "HeadKey" () ((variant "HkDecl" (ConPos (TyCon "TabKey"))) (variant "HkRigid" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "HeadKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "HeadKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "HeadKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HkDecl" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkDecl ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HkRigid" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkRigid ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "headKeyOfCon" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "HeadKey"))))
(DFunDef false "headKeyOfCon" ((PVar "origin") (PVar "name")) (EApp (EVar "HkDecl") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "name"))))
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
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ns" true) (mem "Ident" true) (mem "IdentOrigin" false) (mem "TyConOrigin" true) (mem "identOriginFold" false) (mem "TabKey" true) (mem "tabKeyOf" false) (mem "tabKeyName" false) (mem "tabKeyEq" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "lenKey4" false) (mem "listLen" false) (mem "joinWith" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "get" false) (mem "insert" false) (mem "mapWithKey" false) (mem "values" false))))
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
(DData Public "RegKey" () ((variant "RegKey" (ConPos (TyApp (TyCon "List") (TyCon "TabKey"))))) ())
(DImpl true "Eq" ((TyCon "RegKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegKey" (PVar "$der$a0")) (PCon "RegKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "RegKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegKey" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RegKey ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "regKeyOfTab" (TyFun (TyCon "TabKey") (TyCon "RegKey")))
(DFunDef false "regKeyOfTab" ((PVar "key")) (EApp (EVar "RegKey") (EListLit (EVar "key"))))
(DTypeSig true "regKeyNTab" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "RegKey")))
(DFunDef false "regKeyNTab" ((PVar "keys")) (EApp (EVar "RegKey") (EVar "keys")))
(DTypeSig true "regKeyRender" (TyFun (TyCon "RegKey") (TyCon "String")))
(DFunDef false "regKeyRender" ((PCon "RegKey" (PVar "keys"))) (EBinOp "++" (EApp (EVar "lenKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "listLen") (EVar "keys")))) (ELit (LString "")))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "tabKeyRender")) (EVar "keys")))))
(DTypeSig false "regKeyEq" (TyFun (TyCon "RegKey") (TyFun (TyCon "RegKey") (TyCon "Bool"))))
(DFunDef false "regKeyEq" ((PCon "RegKey" (PVar "k1")) (PCon "RegKey" (PVar "k2"))) (EApp (EApp (EVar "tabKeysEq") (EVar "k1")) (EVar "k2")))
(DTypeSig false "tabKeysEq" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "tabKeysEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "tabKeysEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "tabKeyEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "tabKeysEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "tabKeysEq" (PWild PWild) (EVar "False"))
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
(DFunDef false "regKeyHash" ((PCon "RegKey" (PVar "keys"))) (EApp (EApp (EVar "tabKeysHash") (EVar "keys")) (ELit (LInt 0))))
(DTypeSig false "tabKeysHash" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "tabKeysHash" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "tabKeysHash" ((PCons (PVar "k") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "tabKeysHash") (EVar "rest")) (EApp (EApp (EVar "hashStep") (EVar "acc")) (EApp (EVar "tabKeyHash") (EVar "k")))))
(DTypeSig false "bucketsGet" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "bucketsGet" ((PVar "k") (PVar "table")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EApp (EVar "regKeyHash") (EVar "k"))) (EVar "table"))) (ELam ((PVar "bucket")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "bucket")))))
(DTypeSig false "lookupReg" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "lookupReg" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupReg" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupReg") (EVar "k")) (EVar "rest"))))
(DTypeSig false "bucketsUpdate" (TyFun (TyCon "RegKey") (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "a")) (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "Buckets") (TyVar "a"))))))
(DFunDef false "bucketsUpdate" ((PVar "k") (PVar "f") (PVar "table")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (clause ((PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "regKeyEq") (EVar "k")) (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EApp (EVar "f") (EApp (EVar "Some") (EVar "v")))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "regKeyHash") (EVar "k"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "h")) (EVar "table")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EApp (EVar "go") (EVar "bucket"))) (EVar "table"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insert") (EVar "h")) (EListLit (ETuple (EVar "k") (EApp (EVar "f") (EVar "None"))))) (EVar "table"))))))))
(DTypeSig false "bucketsUnordered" (TyFun (TyApp (TyCon "Buckets") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "RegKey") (TyVar "a")))))
(DFunDef false "bucketsUnordered" ((PVar "table")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "values") (EVar "table"))))
(DData Public "Registry" ("v") ((variant "Registry" (ConPos (TyApp (TyCon "Buckets") (TyVar "v"))))) ())
(DTypeSig true "regEmpty" (TyApp (TyCon "Registry") (TyVar "v")))
(DFunDef false "regEmpty" () (EApp (EVar "Registry") (EVar "Map.empty")))
(DTypeSig true "regLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "regLookupK" ((PVar "k") (PCon "Registry" (PVar "m"))) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m")))
(DTypeSig true "regInsertK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "Registry") (TyVar "v")) (TyApp (TyCon "Registry") (TyVar "v"))))))
(DFunDef false "regInsertK" ((PVar "k") (PVar "v") (PCon "Registry" (PVar "m"))) (EApp (EVar "Registry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam (PWild) (EVar "v"))) (EVar "m"))))
(DData Public "MultiRegistry" ("v") ((variant "MultiRegistry" (ConPos (TyApp (TyCon "Buckets") (TyApp (TyCon "List") (TyVar "v")))))) ())
(DTypeSig true "mregEmpty" (TyApp (TyCon "MultiRegistry") (TyVar "v")))
(DFunDef false "mregEmpty" () (EApp (EVar "MultiRegistry") (EVar "Map.empty")))
(DTypeSig true "mregAddK" (TyFun (TyCon "RegKey") (TyFun (TyVar "v") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v"))))))
(DFunDef false "mregAddK" ((PVar "k") (PVar "v") (PCon "MultiRegistry" (PVar "m"))) (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held"))))) (EVar "m"))))
(DTypeSig true "mregAppendAll" (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "MultiRegistry") (TyVar "v")))))
(DFunDef false "mregAppendAll" ((PCon "MultiRegistry" (PVar "earlier")) (PCon "MultiRegistry" (PVar "later"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "earlier")) (EApp (EVar "MultiRegistry") (EVar "later")) (EIf (EVar "otherwise") (EApp (EVar "MultiRegistry") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "vs"))) (EApp (EApp (EApp (EVar "bucketsUpdate") (EVar "k")) (ELam ((PVar "held")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "held")) (EVar "vs")))) (EVar "m")))) (EVar "earlier")) (EApp (EVar "bucketsUnordered") (EVar "later")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mregLookupK" (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "MultiRegistry") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "mregLookupK" ((PVar "k") (PCon "MultiRegistry" (PVar "m"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "bucketsGet") (EVar "k")) (EVar "m"))))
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
(DData Public "HeadKey" () ((variant "HkDecl" (ConPos (TyCon "TabKey"))) (variant "HkRigid" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "HeadKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "HeadKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HkDecl" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkDecl" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "HkRigid" (PVar "$der$a0")) (PCon "HkRigid" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "HeadKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HkDecl" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkDecl ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HkRigid" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HkRigid ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "headKeyOfCon" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "HeadKey"))))
(DFunDef false "headKeyOfCon" ((PVar "origin") (PVar "name")) (EApp (EVar "HkDecl") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "name"))))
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
