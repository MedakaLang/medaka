# META
source_lines=1845
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted exhaust stage — standalone
-- `checkGuardExhaustiveness` (Phase 91(2)).  Runs on the RAW (pre-desugar)
-- AST — function/where guards are still `EGuards` nodes — and warns when a
-- multi-clause group's guards may fall through with nothing guaranteed to
-- produce a value, *unless* the non-falling-through clauses' patterns already
-- cover every input (decided by the Maranget pattern-matrix `useful` recursion).
--
-- Needs no prelude: the constructor oracle is built from the file's own data
-- decls plus the syntactic builtins (Bool/List/Unit).  Validated byte-for-byte
-- against `dev/diagdump.exe --exhaust` (test/diff_compiler_fmt_test.mdk).  The
-- match/clause exhaustiveness (`checkMatchExhaustive`) is type-aware and lives in
-- typecheck, so it is out of scope here.

import support.diag_codes.{DiagCode(..)}
import frontend.exhaust_search.{Search, newSearch, searchSpent, searchUseful}
import support.stage_count.{stageBump}
import map as Map
import frontend.ast.{
  patHasOr,
  patLoc,
  orElseLoc,
  variantName,
  variantArity,
  fieldName,
  Lit(..),
  Loc,
  Ty(..),
  Constraint(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  InterpPart(..),
  GuardArm(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  Expr(..),
  UseMember(..),
  UsePath(..),
  PropParam(..),
  MethodDefault(..),
  IfaceMethod(..),
  Super(..),
  Require(..),
  ImplMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
  bareDecl,
  Ns(..),
  TyConOrigin(..),
  TabKey(..),
  tabKeyOf,
  tabKeyName,
  identityName,
  ifaceIdentity,
  guardMissName,
}
import list.{
  drop, findMap, indexed, last, replicate, reverse, take, updateAt, zipWith
}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omLookup,
  omHasKey,
  omFromPairs,
}
import support.util.{
  allList,
  anyList,
  listLen,
  reverseL,
  joinNl,
  joinWith,
  splitOnChar,
}

-- ── small helpers ─────────────────────────────────────────────────────────

-- ── synthetic tuple constructor names ─────────────────────────────────────
-- (exported so the type-aware `checkMatchExhaustive` exhaustiveness in typecheck.mdk can
-- reuse the same synthetic per-arity tuple constructor names.)
export
tupleCtorName : Int -> String
tupleCtorName n = "__tuple\{n}__"

-- recover the arity from a tupleCtorName result, else None
tupleArityOfName : String -> Option Int
tupleArityOfName c =
  let cs = stringToChars c
  tupleArityCheck cs (arrayLength cs)

tupleArityCheck : Array Char -> Int -> Option Int
tupleArityCheck cs n
  | n > 9 && charsPrefixTuple cs && charsSuffixUnder cs n =
    parseDigits cs 7 (n - 2)
  | otherwise = None

charsPrefixTuple : Array Char -> Bool
charsPrefixTuple cs =
  arrayGetUnsafe 0 cs == '_'
    && arrayGetUnsafe 1 cs == '_'
    && arrayGetUnsafe 2 cs == 't'
    && arrayGetUnsafe 3 cs == 'u'
    && arrayGetUnsafe 4 cs == 'p'
    && arrayGetUnsafe 5 cs == 'l'
    && arrayGetUnsafe 6 cs == 'e'

charsSuffixUnder : Array Char -> Int -> Bool
charsSuffixUnder cs n =
  arrayGetUnsafe (n - 2) cs == '_' && arrayGetUnsafe (n - 1) cs == '_'

parseDigits : Array Char -> Int -> Int -> Option Int
parseDigits cs start end = parseDigitsGo cs start end 0 False

parseDigitsGo : Array Char -> Int -> Int -> Int -> Bool -> Option Int
parseDigitsGo cs i0 end acc0 seen0 = go i0 acc0 seen0
  where
    go i acc seen
      | i >= end = if seen then Some acc else None
      | isDigitC (arrayGetUnsafe i cs) =
        go (i + 1) (acc * 10 + digitVal (arrayGetUnsafe i cs)) True
      | otherwise = None

isDigitC : Char -> Bool
isDigitC c = c >= '0' && c <= '9'

digitVal : Char -> Int
digitVal c = charCode c - charCode '0'

-- ── constructor keys ──────────────────────────────────────────────────────
-- The key of the constructor [name] whose declaring module is [origin]: its
-- `ifaceIdentity` once resolve has answered, else the spelling.  A constructor the
-- language provides has the spelling alone.  A pattern read before resolve is keyed
-- through the oracle's `spelledKeys`.
export
ctorKey : TyConOrigin -> String -> String
ctorKey (OriginModule m) name = ifaceIdentity (OriginModule m) name
ctorKey _ name = name

-- The key of the constructor a pattern spells [c].
patCtorKey : Oracle -> TyConOrigin -> String -> String
patCtorKey oracle OriginUnresolved c =
  optionOr c (omLookup c oracle.spelledKeys)
patCtorKey _ origin c = ctorKey origin c

-- ── the constructor oracle ────────────────────────────────────────────────
-- type → its constructors; ctor → arity; ctor → its type.  User data first so
-- it overrides the builtins (mirrors Hashtbl.replace's last-wins for find).
-- (exported, with `buildOracle`, so typecheck.mdk's `checkMatchExhaustive` can reuse the
-- same oracle + matrix machinery — see the note at the top of this file.)
-- `typeCtors` is the one table keyed by declaration identity (`TabKey`), not by a
-- bare type name, so two modules' same-named types have a row each.
--
-- Every constructor in these tables, and every `PCon` head of a matrix
-- (`desugarPat`), is a `ctorKey`: two modules' constructors of one name are two
-- keys, so neither's arity, fields or siblings can answer for the other's.
public export data Oracle = Oracle {
  typeCtors : Map.Map TabKey (List String),
  ctorArity : OrdMap Int,
  ctorFields : OrdMap (List String),  -- ctor → declared field names in order (DData ConNamed variants)
  -- ctor → every constructor of its OWN declaration.  An untyped column's
  -- constructor set comes from here, never from the type's spelling: before
  -- resolve two same-named types (a program's `Option` beside the prelude's,
  -- #3465) share one bare type key.  A prelude constructor cannot be reused
  -- (#3471), so a program's own never loses to the prelude's.
  ctorSiblings : OrdMap (List String),
  -- Whether the matrices queried under this oracle may hold an or-pattern.  An
  -- oracle from `buildOracle` says so; `oracleForPats` clears it for a match
  -- whose patterns hold none, so the head scan in `expandOrHeads` is skipped.
  scanOr : Bool,
  -- The search that answers this match's queries, once one of them was too much for the
  -- direct recursion.  Each match and each clause group has its own.
  search : Ref (Option Search),
  -- The steps the direct recursion may still take on the query being answered.
  stepsLeft : Ref Int,
  -- Whether the module under check binds the name `otherwise`, asked only when a
  -- guard is spelled `otherwise`: a plain `Bool` would make every module pay
  -- for the scope walks that answer it.  Every oracle but the guard pass's says
  -- `otherwiseUnbound`.
  otherwiseBound : Unit -> Bool,
  -- Whether resolve rejected the constructor spelling: a clause group with such
  -- a head gets no coverage claim, only resolve's error.  Every oracle but the
  -- guard pass's knows of none.
  rejectedCtor : String -> Bool,
  -- The key of the constructor a pattern resolve has not stamped spells.  Only the
  -- guard pass, which reads such patterns, fills it.
  spelledKeys : OrdMap String,
  -- The spelling the module under check has for a constructor's key, for a message;
  -- the key itself where the module has none.
  keySpelling : String -> String,
}

-- The answer for a module known not to bind `otherwise`: a guard spelled
-- `otherwise` is the prelude's `True`.  The raw guard pass has no scope, so a
-- caller that does check supplies its own answer, because the scope walkers
-- live in modules this one may not import.
export
otherwiseUnbound : Unit -> Bool
otherwiseUnbound () = False

-- The declaration-free oracle is immutable and shared across graph drives.
-- Construct it only when a blank typechecking context first needs it.
builtinOracleCache : Ref (Option Oracle)
builtinOracleCache = Ref None

export
builtinOracle : Unit -> Oracle
builtinOracle () = match !builtinOracleCache
  Some oracle => oracle
  None =>
    let oracle = buildOracle []
    builtinOracleCache := Some oracle
    oracle

export
buildOracle : List Decl -> Oracle
buildOracle decls =
  stageBump "exhaust.oracle"
  let prog = filter hasConstructors (map bareDecl decls)
  Oracle {
    -- The first row of a key is kept, so user data goes ahead of the builtins and
    -- an earlier `data` decl ahead of a later one.
    -- The `data` and `newtype` contributions are composed per decl rather than
    -- appended as two whole passes, and the difference is load-bearing: `prog` on
    -- the Module arm is this module's own decls first, then imported/accumulated
    -- ones (`checkModuleFullDiags`' P0-9 order), and these tables are
    -- first-match-wins.  Two appended passes would put every imported `data` row
    -- ahead of this module's own `newtype` row, so an imported constructor
    -- sharing the newtype's constructor name would win the bare-name arity/type
    -- lookup — the wrong-arity false warning P0-9 records.
    typeCtors =
      addAbsentTab
        Map.empty
        (flatMap (d => dataTypeCtors d ++ newtypeTypeCtors d) prog
          ++ builtinTypeCtors),
    ctorArity =
      oracleMap
        (flatMap (d => dataArity d ++ newtypeArity d) prog ++ builtinArity),
    ctorFields = oracleMap (flatMap dataCtorFields prog),
    ctorSiblings =
      oracleMap
        (flatMap (d => dataSiblings d ++ newtypeSiblings d) prog
          ++ flatMap rowSiblings builtinTypeCtors),
    scanOr = True,
    search = Ref None,
    stepsLeft = Ref 0,
    otherwiseBound = otherwiseUnbound,
    rejectedCtor = _ => False,
    spelledKeys = omEmpty,
    keySpelling = identity,
  }

hasConstructors : Decl -> Bool
hasConstructors (DData {}) = True
hasConstructors (DNewtype {}) = True
hasConstructors _ = False

-- The oracle tables of a run of decls, kept apart from `buildOracle` so a caller that
-- builds one oracle per module over a growing accumulated prefix grows the prefix's
-- tables a batch at a time.  `oracleAccExtend acc ds` is the tables of the prefix the
-- batch [ds] is appended to, and `buildOracleOver acc front` is
-- `buildOracle (front ++ prefix)`: the tables are first-match-wins, so the rows of
-- [front] answer before the prefix's, and the builtin rows after both.  The builtin
-- rows are left out of the prefix tables so a decl appended to them still outranks
-- them.
export data OracleAcc = OracleAcc {
  oaTypeCtors : Map.Map TabKey (List String),
  oaArity : OrdMap Int,
  oaFields : OrdMap (List String),
  oaSiblings : OrdMap (List String),
}

export
oracleAccEmpty : OracleAcc
oracleAccEmpty = OracleAcc {
  oaTypeCtors = Map.empty,
  oaArity = omEmpty,
  oaFields = omEmpty,
  oaSiblings = omEmpty,
}

-- [acc] with the decls [ds] appended after the decls it already covers.
export
oracleAccExtend : OracleAcc -> List Decl -> OracleAcc
oracleAccExtend acc ds = OracleAcc {
  oaTypeCtors =
    addAbsentTab
      acc.oaTypeCtors
      (flatMap (d => dataTypeCtors d ++ newtypeTypeCtors d) ds),
  oaArity =
    addAbsent acc.oaArity (flatMap (d => dataArity d ++ newtypeArity d) ds),
  oaFields = addAbsent acc.oaFields (flatMap dataCtorFields ds),
  oaSiblings =
    addAbsent
      acc.oaSiblings
      (flatMap (d => dataSiblings d ++ newtypeSiblings d) ds),
}

-- The pairs whose key [m] lacks, in order, the first of a repeated key winning.
addAbsent : OrdMap a -> List (String, a) -> OrdMap a
addAbsent m [] = m
addAbsent m ((k, v) :: rest)
  | omHasKey k m = addAbsent m rest
  | otherwise = addAbsent (omInsert k v m) rest

-- `addAbsent` over a table keyed by declaration identity.
addAbsentTab : Map.Map TabKey a -> List (TabKey, a) -> Map.Map TabKey a
addAbsentTab m [] = m
addAbsentTab m ((k, v) :: rest)
  | Map.has k m = addAbsentTab m rest
  | otherwise = addAbsentTab (Map.insert k v m) rest

-- `buildOracle (front ++ prefix)` for the decls [acc] covers.
export
buildOracleOver : OracleAcc -> List Decl -> Oracle
buildOracleOver acc front =
  stageBump "exhaust.oracle"
  Oracle {
    typeCtors =
      fold
        (m row => Map.insert (fst row) (snd row) m)
        (addAbsentTab acc.oaTypeCtors builtinTypeCtors)
        (reverseL (flatMap (d => dataTypeCtors d ++ newtypeTypeCtors d) front)),
    ctorArity =
      omFromPairs
        (reverseL (flatMap (d => dataArity d ++ newtypeArity d) front))
        (addAbsent acc.oaArity builtinArity),
    ctorFields =
      omFromPairs (reverseL (flatMap dataCtorFields front)) acc.oaFields,
    ctorSiblings =
      omFromPairs
        (reverseL (flatMap (d => dataSiblings d ++ newtypeSiblings d) front))
        (addAbsent acc.oaSiblings (flatMap rowSiblings builtinTypeCtors)),
    scanOr = True,
    search = Ref None,
    stepsLeft = Ref 0,
    otherwiseBound = otherwiseUnbound,
    rejectedCtor = _ => False,
    spelledKeys = omEmpty,
    keySpelling = identity,
  }

-- [oracle] for a match whose patterns are [pats]: when none holds an or-pattern,
-- no matrix built from them can, and `expandOrHeads` is skipped.
export
oracleForPats : Oracle -> List Pat -> Oracle
oracleForPats oracle pats =
  { oracle | scanOr = anyList patHasOr pats, search = Ref None }

-- PERF: plain association LISTS for the oracle's four tables make every
-- ctor→arity / type→ctors lookup an O(#ctors) scan.  `usefulCovered` does one
-- per signature constructor, which makes it O(#ctors²) on a wide ADT.  An OrdMap
-- makes each lookup O(log n).
--
-- The lists were consulted with `lookupAssoc`, which returns the FIRST match — the
-- convention the tables are built for (user data is placed ahead of the builtins so
-- it shadows them, and an earlier `data` decl shadows a later one).  `omFromPairs`
-- is last-write-wins, so the pairs are REVERSED before folding them in, which
-- reproduces first-match-wins exactly.
oracleMap : List (String, a) -> OrdMap a
oracleMap pairs = omFromPairs (reverseL pairs) omEmpty

-- ⚠️ `OriginBuiltin`, not `OriginUnresolved`, and it is REQUIRED rather than
-- cosmetic: `headTyconMono` already mints `TkIdent (Ident NsType IdentBuiltin
-- …)` for `Bool`/`List`/`Unit`, and `tabKeyEq` never equates a `TkBare` row
-- with a `TkIdent` lookup — so a bare builtin row would MISS on every
-- builtin-typed match and silently suppress its warning.
builtinTypeCtors : List (TabKey, List String)
builtinTypeCtors = [
  (tabKeyOf NsType OriginBuiltin "Bool", ["True", "False"]),
  (tabKeyOf NsType OriginBuiltin "List", [listConsCtor, listNilCtor]),
  (tabKeyOf NsType OriginBuiltin "Unit", [unitCtor]),
]

-- The matrix spellings of the builtin list and unit constructors.  They are
-- not identifiers, so no program constructor can share them: every oracle
-- table is keyed by bare constructor name, and a `[]` minted as `Nil` would be
-- answered by a program's own `data D = Nil | ...` row, which comes first.
-- `True`/`False` need no such spelling, because resolve already refuses a
-- program constructor of either name.
listNilCtor : String
listNilCtor = "[]"

listConsCtor : String
listConsCtor = "::"

unitCtor : String
unitCtor = "()"

builtinArity : List (String, Int)
builtinArity = [
  ("True", 0),
  ("False", 0),
  (listConsCtor, 2),
  (listNilCtor, 0),
  (unitCtor, 0),
]

dataTypeCtors : Decl -> List (TabKey, List String)
dataTypeCtors (DData { dataName = tyname, dataOrigin = origin, dataCtors = variants }) =
  [(tabKeyOf NsType origin tyname, variantKeys origin variants)]
dataTypeCtors _ = []

variantKeys : TyConOrigin -> List Variant -> List String
variantKeys origin = map (v => ctorKey origin (variantName v))

dataSiblings : Decl -> List (String, List String)
dataSiblings (DData { dataOrigin = origin, dataCtors = variants }) =
  let keys = variantKeys origin variants
  map (k => (k, keys)) keys
dataSiblings _ = []

newtypeSiblings : Decl -> List (String, List String)
newtypeSiblings (DNewtype { newtypeOrigin = origin, newtypeCtor = c }) =
  let key = ctorKey origin c
  [(key, [key])]
newtypeSiblings _ = []

rowSiblings : (TabKey, List String) -> List (String, List String)
rowSiblings (_, names) = map (n => (n, names)) names

dataArity : Decl -> List (String, Int)
dataArity (DData { dataOrigin = origin, dataCtors = variants }) =
  map
    (v =>
      let (name, arity) = variantArity v
      (ctorKey origin name, arity))
    variants
dataArity _ = []

-- The `newtype` peers of the `data` builders above.  A `newtype` has
-- exactly one constructor of exactly one field (`newtypeFieldTy : Ty` is a
-- single type, not a list), so the arity is the literal 1 and there is no
-- `ctorFields` peer: named-field syntax is a `DData`-only spelling, which is
-- what makes `PRec` a `DData`-only concern.
newtypeTypeCtors : Decl -> List (TabKey, List String)
newtypeTypeCtors (DNewtype { newtypeName = tyname, newtypeOrigin = origin, newtypeCtor = c }) =
  [(tabKeyOf NsType origin tyname, [ctorKey origin c])]
newtypeTypeCtors _ = []

newtypeArity : Decl -> List (String, Int)
newtypeArity (DNewtype { newtypeOrigin = origin, newtypeCtor = c }) =
  [(ctorKey origin c, 1)]
newtypeArity _ = []

dataCtorFields : Decl -> List (String, List String)
dataCtorFields (DData { dataOrigin = origin, dataCtors = variants }) =
  flatMap (variantCtorFields origin) variants
dataCtorFields _ = []

variantCtorFields : TyConOrigin -> Variant -> List (String, List String)
variantCtorFields origin (Variant n (ConNamed fs _)) =
  [(ctorKey origin n, map fieldName fs)]
variantCtorFields _ _ = []

oGetCtorFields : Oracle -> String -> Option (List String)
oGetCtorFields oracle c = omLookup c oracle.ctorFields

export
oGetCtors : Oracle -> TabKey -> Option (List String)
oGetCtors oracle t
  | (Some _) <- tupleArityOfName (tabKeyName t) = Some [tabKeyName t]
  | otherwise = Map.get t oracle.typeCtors

oGetArity : Oracle -> String -> Int
oGetArity oracle c
  | (Some a) <- tupleArityOfName c = a
  | otherwise = optionOr 0 (omLookup c oracle.ctorArity)

-- ── pattern → canonical matrix pattern ────────────────────────────────────
export
desugarPat : Oracle -> Pat -> Pat
desugarPat _ PWild = PWild
-- The variable of a guard's miss arm stays, for `patUnreachable`; the matrix reads
-- it as the wildcard it is.
desugarPat _ (p@(PVar name _ _)) = if name == guardMissName then p else PWild
desugarPat _ (PLit (LBool True)) = PCon "True" OriginBuiltin []
desugarPat _ (PLit (LBool False)) = PCon "False" OriginBuiltin []
desugarPat _ (PLit LUnit) = PCon unitCtor OriginBuiltin []
desugarPat _ (PLit l) = PLit l
desugarPat oracle (PTuple ps) =
  PCon (tupleCtorName (listLen ps)) OriginBuiltin (map (desugarPat oracle) ps)
desugarPat oracle (PCon c org args) =
  PCon (patCtorKey oracle org c) org (map (desugarPat oracle) args)
desugarPat oracle (PCons h t) =
  PCon listConsCtor OriginBuiltin [desugarPat oracle h, desugarPat oracle t]
desugarPat _ (PList []) = PCon listNilCtor OriginBuiltin []
desugarPat oracle (PList (h :: rest)) = PCon listConsCtor OriginBuiltin [
  desugarPat oracle h,
  desugarPat oracle (PList rest),
]
desugarPat oracle (PAs _ _ _ p) = desugarPat oracle p
desugarPat oracle (PAnn p _ | PLoc _ p) = desugarPat oracle p
desugarPat oracle (PRec name org fields _) =
  desugarRecPat oracle (patCtorKey oracle org name) org fields
desugarPat _ (PRng lo hi incl) = PRng lo hi incl
desugarPat oracle (POr alts) = POr (map (desugarPat oracle) alts)

desugarRecPat : Oracle -> String -> TyConOrigin -> List RecPatField -> Pat
desugarRecPat oracle name org fields = match oGetCtorFields oracle name
  -- Lower a record pattern to a constructor-tagged row.  This arm handles the
  -- `...` (open) form too: `...` means "and I don't care about the other
  -- FIELDS", never "...the CONSTRUCTOR", and `lookupRecField` already yields
  -- PWild for every declared field this pattern does not mention.  (#1217: an
  -- earlier `PRec _ _ True => PWild` arm sat above this one and discarded the
  -- constructor, making a one-arm `Circle { ... }` match look exhaustive over a
  -- multi-constructor type.)
  -- For each declared field (in declaration order) use the sub-pattern if
  -- mentioned in this pattern, otherwise PWild.  Falls back to PWild if the
  -- constructor's field layout is unknown (e.g. builtins).

  None => PWild
  Some fieldOrder =>
    let written =
      fold
        (acc (RecPatField f _ _ mPat) => omInsert f mPat acc)
        omEmpty
        (reverse fields)
    PCon name org (map (lookupRecField oracle written) fieldOrder)

-- [fields] is what the pattern writes for each field it mentions, the first mention
-- of a repeated one.
lookupRecField : Oracle -> OrdMap (Option Pat) -> String -> Pat
lookupRecField oracle fields fn = match omLookup fn fields
  None => PWild
  Some None => PWild  -- field pun: binds, irrefutable → wildcard for coverage
  Some (Some p) => desugarPat oracle p

-- ── matrix operations ─────────────────────────────────────────────────────
-- PERF: these three must not share one higher-order `filterMapRows f pmat`, with
-- `f` a partial application (`specConRow c arity`).  A call to an OPAQUE function
-- value goes through the runtime's generic apply path, which allocates per call —
-- and these are the innermost loop of the Maranget recursion, run once per matrix
-- ROW per signature CONSTRUCTOR.  On an N-constructor ADT matched by N arms that
-- is N² generic applies, and it was the single largest allocation source in
-- exhaustiveness checking (~108 MB at N=1000).  Open-coding each as a direct
-- recursion makes the inner call a statically-known one: same rows, same order,
-- no allocation per row visited.
specializeCon : String -> Int -> List (List Pat) -> List (List Pat)
specializeCon c arity rows = go rows
  where
    go [] = []
    go (row :: rest) = match specConRow c arity row
      Some r => r :: go rest
      None => go rest

specConRow : String -> Int -> List Pat -> Option (List Pat)
specConRow _ _ [] = None
specConRow c _ ((PCon c2 _ args) :: rest)
  | c2 == c = Some (args ++ rest)
  | otherwise = None
specConRow _ arity ((PWild | PVar _ _ _) :: rest) =
  Some (replicate arity PWild ++ rest)
specConRow _ _ _ = None

specializeLit : Lit -> List (List Pat) -> List (List Pat)
specializeLit _ [] = []
specializeLit l (row :: rest) = match specLitRow l row
  Some r => r :: specializeLit l rest
  None => specializeLit l rest

specLitRow : Lit -> List Pat -> Option (List Pat)
specLitRow _ [] = None
specLitRow l ((PLit l2) :: rest) = if litEq l2 l then Some rest else None
specLitRow _ ((PWild | PVar _ _ _) :: rest) = Some rest
specLitRow _ _ = None

-- Alloc-free literal equality (#988, mirroring `litEq` in core_ir_lower.mdk from
-- #970/#978). The derived `Eq Lit` (`l2 == l`) ALLOCATES on every call, so the
-- per-branch matrix rescan in `specializeLit`/`specLitRow` ran O(arms^2) allocation
-- when exhaustiveness-checking a wide literal `match`. Comparing the primitive
-- fields directly allocates nothing and returns the IDENTICAL Bool as `Eq Lit`
-- (verified in #978, incl. NaN / -0.0 edges — Float uses the same `==`). Kept local
-- rather than imported: exhaust runs in `frontend` (inside typecheck) and nothing in
-- `frontend` depends on `ir/`, so sharing across that layer boundary is not clean.
litEq : Lit -> Lit -> Bool
litEq (LInt a) (LInt b) = a == b
litEq (LFloat a) (LFloat b) = a == b
litEq (LString a) (LString b) = a == b
litEq (LChar a) (LChar b) = a == b
litEq (LByte a) (LByte b) = a == b
-- A `U8` column holds both spellings of a byte.
litEq (LByte a) (LInt b) = a == b
litEq (LInt a) (LByte b) = a == b
litEq (LBool a) (LBool b) = a == b
litEq LUnit LUnit = True
litEq (LU64 ah al) (LU64 bh bl) = ah == bh && al == bl
litEq (LI64 ah al) (LI64 bh bl) = ah == bh && al == bl
litEq _ _ = False

defaultMatrix : List (List Pat) -> List (List Pat)
defaultMatrix [] = []
defaultMatrix (row :: rest) = match defRow row
  Some r => r :: defaultMatrix rest
  None => defaultMatrix rest

defRow : List Pat -> Option (List Pat)
defRow ((PWild | PVar _ _ _) :: rest) = Some rest
defRow _ = None

headCtors : List (List Pat) -> List String
headCtors [] = []
headCtors (((PCon c _ _) :: _) :: rest) = c :: headCtors rest
headCtors (_ :: rest) = headCtors rest

-- The constructor set of a column: the given type's, or, for an untyped
-- column, the head constructors' own declaration's (`ctorSiblings`).  The
-- untyped arm does not round-trip through the constructor's type key: before
-- resolve that key is the bare spelling, which two same-named types share
-- (#3465), and a round trip answered with whichever declaration came first
-- (a false warning, or none at all against a constructor-less `extern data`).
columnCtors : Oracle -> Option TabKey -> List (List Pat) -> Option (List String)
columnCtors oracle (Some t) _ = oGetCtors oracle t
columnCtors oracle None pmat = siblingsOfHeads oracle (headCtors pmat)

-- Every constructor of [c]'s own declaration (a tuple is its own set).
export
oGetCtorSiblings : Oracle -> String -> Option (List String)
oGetCtorSiblings oracle c
  | (Some _) <- tupleArityOfName c = Some [c]
  | otherwise = omLookup c oracle.ctorSiblings

siblingsOfHeads : Oracle -> List String -> Option (List String)
siblingsOfHeads _ [] = None
siblingsOfHeads oracle (c :: cs) = match oGetCtorSiblings oracle c
  Some names => Some names
  None => siblingsOfHeads oracle cs

-- ── usefulness (the Maranget recursion) ───────────────────────────────────
-- Whether some value matches [query] and no row of [pmat].  The recursion decides a
-- column at a time from the left, which takes time exponential in the columns of some
-- matrices; after `directSteps` steps `exhaust_search` answers instead.  `True` when that
-- gives up as well: no arm is called unreachable, and no match exhaustive, unproved.
export
useful : Oracle -> Option TabKey -> List (List Pat) -> List Pat -> Bool
useful _ _ [] _ = True
useful oracle col0 pmat query = match !oracle.search
  Some s => searchUseful s pmat query
  None =>
    oracle.stepsLeft := directSteps pmat
    let answer = usefulIn oracle col0 pmat query
    if !oracle.stepsLeft > 0 then
      answer
    else
      searchUseful (startSearch oracle) pmat query

-- The steps the direct recursion may take: the ones a match of [pmat]'s size takes
-- without a blow-up, over a floor that costs no time to speak of.
directSteps : List (List Pat) -> Int
directSteps pmat = 10000 + 4 * listLen pmat

startSearch : Oracle -> Search
startSearch oracle =
  let s = newSearch (oGetArity oracle) (oGetCtorSiblings oracle) searchBudget
  oracle.search := Some s
  s

-- The matrix cells the search of one match may read.
searchBudget : Int
searchBudget = 20000000

usefulIn : Oracle -> Option TabKey -> List (List Pat) -> List Pat -> Bool
usefulIn _ _ [] _ = True
usefulIn _ _ (_ :: _) [] = False
usefulIn oracle col0 pmat (h :: restQ)
  | !oracle.stepsLeft <= 0 = True
  | otherwise =
    oracle.stepsLeft := !oracle.stepsLeft - 1
    usefulHead oracle col0 (expandOrHeads oracle pmat) h restQ

-- A row whose head is an or-pattern stands for one row per alternative.  Expanding
-- at the head, where the column is being decided, keeps the matrix at its source
-- size until a recursion step reaches the or-pattern.  An alternative may itself
-- desugar to an or-pattern (`x@(A | B)`), so the expansion repeats.
expandOrHeads : Oracle -> List (List Pat) -> List (List Pat)
expandOrHeads oracle pmat
  | oracle.scanOr && anyList isOrHead pmat = expandOrRows pmat
  | otherwise = pmat

isOrHead : List Pat -> Bool
isOrHead ((POr _) :: _) = True
isOrHead _ = False

expandOrRows : List (List Pat) -> List (List Pat)
expandOrRows [] = []
expandOrRows (((POr alts) :: tl) :: rows) =
  expandOrRows (map (:: tl) alts ++ rows)
expandOrRows (row :: rows) = row :: expandOrRows rows

usefulHead : Oracle ->
  Option TabKey ->
  List (List Pat) ->
  Pat ->
  List Pat ->
  Bool
usefulHead oracle _ pmat (PCon c _ args) restQ =
  usefulIn oracle None (specializeCon c (listLen args) pmat) (args ++ restQ)
usefulHead oracle _ pmat (PLit l) restQ =
  usefulIn oracle None (specializeLit l pmat) restQ
usefulHead oracle col0 pmat (POr alts) restQ =
  anyList (a => usefulIn oracle col0 pmat (a :: restQ)) alts
usefulHead oracle col0 pmat _ restQ = usefulWild oracle col0 pmat restQ

usefulWild : Oracle -> Option TabKey -> List (List Pat) -> List Pat -> Bool
usefulWild oracle col0 pmat restQ =
  usefulWildCtors oracle (columnCtors oracle col0 pmat) pmat restQ

usefulWildCtors : Oracle ->
  Option (List String) ->
  List (List Pat) ->
  List Pat ->
  Bool
usefulWildCtors oracle None pmat restQ =
  usefulIn oracle None (defaultMatrix pmat) restQ
usefulWildCtors oracle (Some ctors) pmat restQ =
  usefulCovered oracle ctors pmat restQ

-- PERF: this is the hot spot of the whole checker.  A naive shape would
--   (a) decide coverage with `allCovered ctors (headCtors pmat)` — an O(#ctors ×
--       #rows) list-membership scan; and
--   (b) call `specializeCon` once per signature constructor, each call re-scanning
--       the ENTIRE matrix.
-- Both are O(N²) for an N-constructor `data` matched by N arms, and together they
-- are the dominant cost of exhaustiveness checking.
--
-- Instead, bucket the matrix's rows by head constructor in ONE pass.  The bucket
-- KEYS are exactly the head-constructor set, so coverage becomes an O(log N) lookup
-- per constructor; and each branch is handed its own rows rather than re-filtering
-- all of them.
--
-- One subtlety: a WILDCARD-headed row belongs to EVERY constructor's specialised
-- matrix, so buckets alone do not reproduce `specializeCon` when the matrix has
-- one.  Rather than splice wildcard rows back into each bucket (which would also
-- move them to the end, perturbing row order), we fall back to the original
-- per-constructor scan in that case.  It is rare and self-limiting: `allCovered`
-- holds with a wildcard row present only when the match already names every
-- constructor AND adds a redundant catch-all — which we warn about anyway.
usefulCovered : Oracle -> List String -> List (List Pat) -> List Pat -> Bool
usefulCovered oracle ctors pmat restQ =
  usefulBuckets oracle ctors pmat restQ (headBuckets pmat omEmpty)

usefulBuckets : Oracle ->
  List String ->
  List (List Pat) ->
  List Pat ->
  OrdMap (List (List Pat)) ->
  Bool
usefulBuckets oracle ctors pmat restQ buckets
  | not (allCovered ctors buckets) =
    usefulIn oracle None (defaultMatrix pmat) restQ
  | anyWildHead pmat = anyList (usefulBranch oracle pmat restQ) ctors
  | otherwise = anyList (usefulBranchIn oracle buckets restQ) ctors

-- The matrix's rows grouped by head constructor, with that head STRIPPED
-- (`args ++ rest`) — i.e. exactly the rows `specializeCon c` keeps, for every `c`
-- at once, provided no row has a wildcard head (see `usefulCovered`).  Rows are
-- prepended, so a bucket comes out in reverse row order and is reversed on read.
headBuckets : List (List Pat) ->
  OrdMap (List (List Pat)) ->
  OrdMap (List (List Pat))
headBuckets [] acc = acc
headBuckets (row :: rest) acc = headBuckets rest (headBucketRow row acc)

headBucketRow : List Pat -> OrdMap (List (List Pat)) -> OrdMap (List (List Pat))
headBucketRow ((PCon c _ args) :: tl) acc =
  omInsert c (args ++ tl :: optionOr [] (omLookup c acc)) acc
headBucketRow _ acc = acc

anyWildHead : List (List Pat) -> Bool
anyWildHead [] = False
anyWildHead (((PWild | PVar _ _ _) :: _) :: _) = True
anyWildHead (_ :: rest) = anyWildHead rest

-- The signature is fully covered when every constructor heads at least one row —
-- i.e. has a bucket.  (Same predicate as the old `allCovered ctors (headCtors
-- pmat)`: `headCtors` collects exactly the `PCon` heads, which are exactly the
-- bucket keys.)
allCovered : List String -> OrdMap (List (List Pat)) -> Bool
allCovered ctors buckets = allList (c => omHasKey c buckets) ctors

usefulBranch : Oracle -> List (List Pat) -> List Pat -> String -> Bool
usefulBranch oracle pmat restQ c =
  let a = oGetArity oracle c
  usefulIn oracle None (specializeCon c a pmat) (replicate a PWild ++ restQ)

-- `usefulBranch` with the constructor's rows taken from the prebuilt bucket instead
-- of re-scanning the matrix.  Only reached when the matrix has no wildcard-headed
-- row, where the bucket IS `specializeCon c a pmat` — same rows, same order.
usefulBranchIn : Oracle ->
  OrdMap (List (List Pat)) ->
  List Pat ->
  String ->
  Bool
usefulBranchIn oracle buckets restQ c =
  let a = oGetArity oracle c
  let rows = reverseL (optionOr [] (omLookup c buckets))
  usefulIn oracle None rows (replicate a PWild ++ restQ)

-- ── redundant / unreachable-arm detection ─────────────────────────────────
-- The dual of exhaustiveness: an arm is UNREACHABLE when its pattern matches no
-- value the EARLIER arms don't already catch — i.e. its query pattern is not
-- `useful` against the matrix of the preceding arm patterns.  `checkMatchRedundant`
-- (typecheck) folds arms left-to-right and feeds only UNGUARDED predecessors into
-- `precMatrix` (a guarded arm may fail its guard at runtime, so it can't render a
-- later same-shape arm dead) — which is exactly what keeps this conservative: we
-- flag an arm only when it is provably dead via unconditional predecessors.
export
patUnreachable : Oracle -> Option TabKey -> List (List Pat) -> Pat -> Bool
patUnreachable _ _ _ (PVar _ _ _) = False
patUnreachable oracle col0 precMatrix qpat =
  not (useful oracle col0 precMatrix [qpat])

-- The head keys (`headKey`) that rows of patterns have at one position, each with those
-- of the rows it heads at every argument of its constructor, and whether some row's
-- pattern there has none.
public export data HeadRows = HeadRows {
  hrKeys : OrdMap (List HeadRows),
  hrUnkeyed : Bool,
}

export
noHeadRows : HeadRows
noHeadRows = HeadRows { hrKeys = omEmpty, hrUnkeyed = False }

-- [heads] with the row [p] added; an or-pattern is a row for each alternative.
export
noteHeads : Pat -> HeadRows -> HeadRows
noteHeads (POr alts) heads = fold (h a => noteHeads a h) heads alts
noteHeads p heads = match headKey p
  None => { heads | hrUnkeyed = True }
  Some key =>
    let args = ctorArgs p
    let below = match omLookup key heads.hrKeys
      Some rows => rows
      None => map (_ => noHeadRows) args
    { heads | hrKeys = omInsert key (noteArgs args below) heads.hrKeys }

-- A row that lacks an argument others have says nothing of it.
noteArgs : List Pat -> List HeadRows -> List HeadRows
noteArgs _ [] = []
noteArgs [] below = map (h => { h | hrUnkeyed = True }) below
noteArgs (p :: ps) (h :: hs) = noteHeads p h :: noteArgs ps hs

ctorArgs : Pat -> List Pat
ctorArgs (PCon _ _ args) = args
ctorArgs _ = []

-- Whether [p] matches a value that no row of [heads] does because at one position, whose
-- key and those above it every row states, no row the keys above lead to has [p]'s.
-- PERF: the exact test (`patUnreachable`) reads every row for each arm.
export
escapesHeads : HeadRows -> Pat -> Bool
escapesHeads heads p
  | heads.hrUnkeyed = False
  | otherwise = match p
    POr alts => anyList (escapesHeads heads) alts
    _ => match headKey p
      None => False
      Some key => match omLookup key heads.hrKeys
        None => True
        Some below => anyEscapes below (ctorArgs p)

anyEscapes : List HeadRows -> List Pat -> Bool
anyEscapes (h :: hs) (p :: ps) = escapesHeads h p || anyEscapes hs ps
anyEscapes _ _ = False

-- What a value must be headed by to match [p].  A float literal has none: `0.0` and
-- `-0.0` match each other and do not print alike.
export
headKey : Pat -> Option String
headKey (PCon c _ _) = Some "con \{c}"
headKey (PLit (LInt n | LByte n)) = Some "int \{intToString n}"
headKey (PLit (LChar c)) = Some "char \{c}"
headKey (PLit (LString s)) = Some "string \{s}"
headKey (PLit (LFloat _ | LBool _ | LUnit | LU64 _ _ | LI64 _ _)) = None
headKey (PVar _ _ _ | PWild | PCons _ _ | PTuple _ | PList _ | PAs _ _ _ _ | PRng _ _ _ | PRec _ _ _ _ | PAnn _ _ | POr _ | PLoc _ _) =
  None

-- An alternative of an or-pattern no value reaches: its position, counted from 1, and
-- whether the or-pattern stands inside a larger pattern.
public export data DeadAlt = DeadAlt Bool Int deriving (Eq, Debug)

-- The alternatives of the reachable arm pattern [pat] that the rows of [precMatrix], or (in
-- an unguarded arm only) the alternatives before them in the same or-pattern, already
-- cover, each with its place.  A guarded arm re-tries later alternatives when the guard fails, so an
-- earlier alternative never covers a later one there.
export
unreachableAlts : Oracle ->
  Option TabKey ->
  List (List Pat) ->
  Bool ->
  Pat ->
  List (DeadAlt, Option Loc)
unreachableAlts oracle col0 precMatrix unguarded pat
  | oracle.scanOr = deadIn False identity precMatrix pat
  | otherwise = []
  where
    -- The dead alternatives of the or-patterns of [p]: [nested] says whether [p]
    -- stands inside a larger pattern, [place] puts a pattern where [p] is in the
    -- arm's, and [covered] is what comes before [p] is tried.
    deadIn nested place covered (POr alts) =
      deadFrom nested place 1 covered alts
    deadIn _ place covered (PCon c org args) =
      deadAmong (PCon c org >> place) covered args
    deadIn _ place covered (PTuple args) =
      deadAmong (PTuple >> place) covered args
    deadIn _ place covered (PList args) =
      deadAmong (PList >> place) covered args
    deadIn _ place covered (PCons h t) =
      deadIn True (q => place (PCons q t)) covered h
        ++ deadIn True (q => place (PCons h q)) covered t
    deadIn _ place covered (PRec c org fields rest) =
      flatMap
        ((i, RecPatField n l bid sub) => match sub
          Some p =>
            let within q =
              let field = RecPatField n l bid (Some q)
              place (PRec c org (updateAt i field fields) rest)
            deadIn True within covered p
          None => [])
        (indexed fields)
    deadIn nested place covered (PLoc _ p | PAs _ _ _ p | PAnn p _) =
      deadIn nested place covered p
    deadIn _ _ _ (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = []
    deadAmong place covered args =
      flatMap
        ((i, arg) => deadIn True (q => place (updateAt i q args)) covered arg)
        (indexed args)
    -- The alternatives from the [k]th on.  What is dead inside a dead alternative
    -- is dead with it, and is not reported again.
    deadFrom _ _ _ _ [] = []
    deadFrom nested place k covered (a :: rest) =
      let q = desugarPat oracle (place a)
      let covered2 = if unguarded then [q] :: covered else covered
      let later = deadFrom nested place (k + 1) covered2 rest
      if patUnreachable oracle col0 covered q then
        (DeadAlt nested k, patLoc a) :: later
      else
        deadIn True place covered a ++ later

-- Does the (RAW, pre-desugar) pattern contain a range anywhere?  `desugarPat`
-- keeps a `PRng` as a head that matches no constructor and no literal, so for
-- exhaustiveness a range covers nothing (it UNDER-approximates: a set of ranges
-- that together cover a finite type still warns).  Redundancy must not do the
-- same in reverse: a range arm that is never accumulated into the covered matrix
-- can only miss a dead arm, never flag a reachable one.  `checkMatchRedundant`
-- uses this to keep range-bearing arms OUT of the covered matrix.
export
patHasRange : Pat -> Bool
patHasRange (PRng _ _ _) = True
patHasRange (PCon _ _ args) = anyList patHasRange args
patHasRange (PCons h t) = patHasRange h || patHasRange t
patHasRange (PTuple ps) = anyList patHasRange ps
patHasRange (PList ps) = anyList patHasRange ps
patHasRange (PAs _ _ _ p) = patHasRange p
patHasRange (POr ps) = anyList patHasRange ps
patHasRange (PRec _ _ fields _) = anyList recFieldHasRange fields
patHasRange (PAnn p _ | PLoc _ p) = patHasRange p
patHasRange (PVar _ _ _ | PWild | PLit _) = False

recFieldHasRange : RecPatField -> Bool
recFieldHasRange (RecPatField _ _ _ None) = False
recFieldHasRange (RecPatField _ _ _ (Some p)) = patHasRange p

-- ── witness extraction (the Maranget `I` algorithm) ───────────────────────
-- A witness-producing companion to `useful`: when the ALL-WILDCARD query of
-- `ncols` columns is useful against `pmat` (i.e. the match is non-exhaustive),
-- return a concrete uncovered pattern vector; `None` when the match is
-- exhaustive.  `checkMatchExhaustive` drives it with `ncols = 1` (a single
-- scrutinee column) and reads the head witness pattern for the diagnostic.
-- This mirrors `useful`'s wildcard-query path exactly — constructor-complete
-- columns recurse into each branch; an incomplete column NAMES a missing
-- constructor and recurses on the default matrix — so the two never disagree
-- on whether the warning fires.
--
-- Where the direct recursion takes too many steps, `exhaust_search` says of each branch
-- whether it holds a witness before the branch is entered, so the witness is the same
-- one.  `None` too when that search gives up.
export
usefulWitness : Oracle ->
  Option TabKey ->
  List (List Pat) ->
  Int ->
  Option (List Pat)
usefulWitness oracle col0 pmat ncols = match !oracle.search
  Some s => witnessIn (searchedBranches s) oracle col0 pmat ncols
  None =>
    oracle.stepsLeft := directSteps pmat
    let found =
      witnessIn (countedBranches oracle.stepsLeft) oracle col0 pmat ncols
    if !oracle.stepsLeft > 0 then
      found
    else
      witnessIn (searchedBranches (startSearch oracle)) oracle col0 pmat ncols

-- Whether to look for a witness in a branch: its rows and how many columns they have.
type Enters = List (List Pat) -> Int -> Bool

countedBranches : Ref Int -> Enters
countedBranches steps =
  _ _ =>
    steps := !steps - 1
    !steps > 0

searchedBranches : Search -> Enters
searchedBranches s =
  rows ncols =>
    searchUseful s rows (replicate ncols PWild) && not (searchSpent s)

witnessIn : Enters ->
  Oracle ->
  Option TabKey ->
  List (List Pat) ->
  Int ->
  Option (List Pat)
witnessIn _ _ _ [] ncols = Some (replicate ncols PWild)
witnessIn _ _ _ (_ :: _) 0 = None
witnessIn enters oracle col0 pmat0 ncols =
  let pmat = expandOrHeads oracle pmat0
  witnessWild enters oracle (columnCtors oracle col0 pmat) pmat ncols

-- An unknown/open column (no signature — e.g. an Int scrutinee matched by
-- literals): recurse on the default matrix and prepend a bare wildcard head.
witnessWild : Enters ->
  Oracle ->
  Option (List String) ->
  List (List Pat) ->
  Int ->
  Option (List Pat)
witnessWild enters oracle None pmat ncols =
  witnessPrepend
    PWild
    (witnessIn enters oracle None (defaultMatrix pmat) (ncols - 1))
witnessWild enters oracle (Some ctors) pmat ncols =
  witnessSig enters oracle ctors pmat ncols

witnessSig : Enters ->
  Oracle ->
  List String ->
  List (List Pat) ->
  Int ->
  Option (List Pat)
witnessSig enters oracle ctors pmat ncols =
  let buckets = headBuckets pmat omEmpty
  if allCovered ctors buckets then
    -- Wildcard rows belong to every branch; constructor-only matrices can reuse
    -- the rows already bucketed for coverage, in their original order.
    let branchRows =
      if anyWildHead pmat then
        c => specializeCon c (oGetArity oracle c) pmat
      else
        c => reverseL (optionOr [] (omLookup c buckets))
    firstWitnessBranch enters oracle ctors branchRows ncols
  else
    map
      (missingCtorPat oracle ctors buckets :: _)
      (witnessIn enters oracle None (defaultMatrix pmat) (ncols - 1))

-- Complete signature at this column: the first constructor branch that is still
-- useful yields the (possibly nested) witness.
firstWitnessBranch : Enters ->
  Oracle ->
  List String ->
  (String -> List (List Pat)) ->
  Int ->
  Option (List Pat)
firstWitnessBranch enters oracle xs0 branchRows ncols = go xs0
  where
    go [] = None
    go (c :: cs) = match witnessBranch enters oracle c (branchRows c) ncols
      Some w => Some w
      None => go cs

witnessBranch : Enters ->
  Oracle ->
  String ->
  List (List Pat) ->
  Int ->
  Option (List Pat)
witnessBranch enters oracle c rows ncols =
  let a = oGetArity oracle c
  let width = a + ncols - 1
  if enters rows width then
    map
      (ws => PCon c OriginUnresolved (take a ws) :: drop a ws)
      (witnessIn enters oracle None rows width)
  else
    None

witnessPrepend : Pat -> Option (List Pat) -> Option (List Pat)
witnessPrepend _ None = None
witnessPrepend p (Some ws) = Some (p :: ws)

-- The first constructor of the signature not present at the column head, wrapped
-- with wildcard arguments (its arity).  Falls back to a bare wildcard if every
-- listed constructor is present (shouldn't happen on the incomplete branch).
missingCtorPat : Oracle -> List String -> OrdMap (List (List Pat)) -> Pat
missingCtorPat oracle ctors present = match firstMissing ctors present
  None => PWild
  Some c => PCon c OriginUnresolved (replicate (oGetArity oracle c) PWild)

firstMissing : List String -> OrdMap (List (List Pat)) -> Option String
firstMissing [] _ = None
firstMissing (c :: cs) present =
  if omHasKey c present then firstMissing cs present else Some c

-- ── witness → compact surface syntax ──────────────────────────────────────
-- Render a witness pattern for the diagnostic message.  Witnesses only ever
-- carry `PCon`/`PWild`, so the general pattern printer is overkill; this maps
-- the canonical matrix constructors back to their surface form (`[]`/`::`/
-- tuples/`()`) and names user constructors, by the name in their key, with
-- wildcard arguments.
export
renderWitness : Pat -> String
renderWitness p = renderWit False p

renderWit : Bool -> Pat -> String
renderWit paren (PCon c _ args) = renderConWit paren c args
renderWit _ _ = "_"

renderConWit : Bool -> String -> List Pat -> String
renderConWit paren c args
  | c == listNilCtor = "[]"
  | c == listConsCtor = renderCons paren args
  | c == unitCtor = "()"
  | (Some _) <- tupleArityOfName c =
    "(\{joinWith ", " (map (renderWit False) args)})"
  | isEmptyArgs args = identityName c
  | otherwise =
    parenWrapWit
      paren
      "\{identityName c} \{joinWith " " (map (renderWit True) args)}"

renderCons : Bool -> List Pat -> String
renderCons paren (h :: t :: _) =
  parenWrapWit paren "\{renderWit True h} :: \{renderWit False t}"
renderCons _ _ = "_ :: _"

isEmptyArgs : List Pat -> Bool
isEmptyArgs [] = True
isEmptyArgs (_ :: _) = False

parenWrapWit : Bool -> String -> String
parenWrapWit True s = "(\{s})"
parenWrapWit False s = s

-- ── guard totality ────────────────────────────────────────────────────────
-- Whether [p] matches every value of its type.
isIrrefutablePat : Oracle -> Pat -> Bool
isIrrefutablePat oracle p =
  plainParameter p
    || recFieldsKnown oracle p
      && not (useful oracle None [[desugarPat oracle p]] [PWild])

-- `bound` is `oracle.otherwiseBound`: when the module binds `otherwise`, the
-- spelling no longer means the prelude's `True`.
boolAlwaysTrue : (Unit -> Bool) -> Expr -> Bool
-- strip ELoc: guard conditions arrive
-- wrapped from the parser, so `otherwise`/`True` must be matched through it.
boolAlwaysTrue bound (ELoc _ e) = boolAlwaysTrue bound e
boolAlwaysTrue bound (EDoOrigin _ e) = boolAlwaysTrue bound e
boolAlwaysTrue bound (EVar "otherwise") = not (bound ())
boolAlwaysTrue _ (EVar "True") = True
boolAlwaysTrue _ (ELit (LBool True)) = True
boolAlwaysTrue _ _ = False

guardAlwaysFires : Oracle -> Guard -> Bool
guardAlwaysFires oracle (GBool e) = boolAlwaysTrue oracle.otherwiseBound e
guardAlwaysFires oracle (GBind p _) = isIrrefutablePat oracle p

guardsDecidablyExhaustive : Oracle -> List Guard -> Bool
guardsDecidablyExhaustive oracle gs = allList (guardAlwaysFires oracle) gs

guardArmsTotal : Oracle -> List GuardArm -> Bool
guardArmsTotal oracle arms = anyList (guardArmTotal oracle) arms

guardArmTotal : Oracle -> GuardArm -> Bool
guardArmTotal oracle (GuardArm gs _) = guardsDecidablyExhaustive oracle gs

-- a clause is (params, body); decide guard totality / guarded-partiality
clauseGuardsTotal : Oracle -> (List Pat, Expr) -> Bool
clauseGuardsTotal oracle c = not (clauseIsGuardedPartial oracle c)

clauseIsGuardedPartial : Oracle -> (List Pat, Expr) -> Bool
clauseIsGuardedPartial oracle (_, body) = match underWhere body
  EGuards arms => not (guardArmsTotal oracle arms)
  _ => False

-- A clause's body without its `where` bindings, which its guards can read.
underWhere : Expr -> Expr
underWhere (ELetGroup _ body) = underWhere body
underWhere body = body

clausePats : (List Pat, Expr) -> List Pat
clausePats (pats, _) = pats

-- ── check one same-name clause group ──────────────────────────────────────
guardWarning : String
guardWarning = "Warning: guards may not be exhaustive"

-- Variables and wildcards accept every argument. A guard can still fall through.
plainCatchAll : (List Pat, Expr) -> Bool
plainCatchAll (pats, body) = match underWhere body
  EGuards _ => False
  _ => allList plainParameter pats

plainParameter : Pat -> Bool
plainParameter (PVar _ _ _) = True
plainParameter PWild = True
plainParameter (PLoc _ p) = plainParameter p
plainParameter _ = False

-- Each warning carries an optional per-group source location (recovered from the
-- first clause body's `ELoc` wrapper), so the CLI can render `file:L:C:` like the
-- `match`-path non-exhaustiveness warnings do.
checkGroup : Oracle ->
  String ->
  List (List Pat, Expr) ->
  List (DiagCode, String, Option Loc)
checkGroup _ _ [clause]
  | plainCatchAll clause = []
checkGroup oracle0 name clauses
  -- A ragged group is rejected by resolve (`ClauseArityMismatch`); its rows
  -- cannot form a matrix, so no coverage claim is made about it.
  | anyList (c => listLen (clausePats c) /= groupArity clauses) clauses = []
  -- Nor about a group one of whose constructor heads resolve rejected: that
  -- error is the one the group gets.
  | anyList (c => anyList (holdsRejectedCtor oracle) (clausePats c)) clauses =
    []
  | otherwise =
    checkGroupCoverage oracle name clauses
      ++ unreachableClauses oracle name clauses
  where
    oracle = { oracle0 | search = Ref None }

checkGroupCoverage : Oracle ->
  String ->
  List (List Pat, Expr) ->
  List (DiagCode, String, Option Loc)
checkGroupCoverage oracle name clauses
  -- A group with a *guarded partial* clause → the guard may fall through; keep
  -- the flat "guards may not be exhaustive" wording (guard gaps aren't named by a
  -- constructor witness).
  | anyList (clauseIsGuardedPartial oracle) clauses =
    checkGroupCovered oracle clauses
  -- Otherwise a plain constructor-matching group: warn when its patterns don't
  -- cover every constructor, naming the missing case like the `match` path.
  | otherwise = checkGroupClauses oracle name clauses

-- A clause is unreachable when the earlier clauses whose guards cannot fall
-- through accept every argument list it does.  A clause without parameters is a
-- repeated definition, not a case of one.
unreachableClauses : Oracle ->
  String ->
  List (List Pat, Expr) ->
  List (DiagCode, String, Option Loc)
unreachableClauses oracle name clauses
  | groupArity clauses == 0 = []
  | otherwise = go [] (replicate (groupArity clauses) noHeadRows) clauses
  where
    -- [prec] is the rows of the reachable clauses passed, newest first (`useful`
    -- reads them as a set), and [cols] what heads each of their columns.
    go _ _ [] = []
    go prec cols ((c@(pats, body)) :: rest) =
      let row = map (desugarPat oracle) pats
      let covers =
        clauseGuardsTotal oracle c && allList (coversWhatItMatches oracle) pats
      -- PERF: `useful` scans every row of [prec].
      if not (anyEscapes cols row || useful oracle None prec row) then
        (
            WUnreachableClause,
            unreachableClauseMsg name,
            clauseLoc (pats, body),
          )
          :: go prec cols rest
      else if covers then
        go (row :: prec) (zipWith noteHeads row cols) rest
      else
        go prec cols rest

unreachableClauseMsg : String -> String
unreachableClauseMsg name =
  "Warning: unreachable clause of `\{name}`; earlier clauses already cover it"

-- Whether the canonical form of [p] matches no more than [p] does: a range has
-- none, and a record pattern of a constructor whose fields are not known reads
-- as a wildcard.
coversWhatItMatches : Oracle -> Pat -> Bool
coversWhatItMatches oracle p = not (patHasRange p) && recFieldsKnown oracle p

-- Whether the oracle knows the fields of every record pattern in [p].
recFieldsKnown : Oracle -> Pat -> Bool
recFieldsKnown oracle p = allList (knownFields oracle) (patRecCtors p)

knownFields : Oracle -> (TyConOrigin, String) -> Bool
knownFields oracle (org, c) =
  isSome (oGetCtorFields oracle (patCtorKey oracle org c))

-- The constructors of the record patterns in [p].
patRecCtors : Pat -> List (TyConOrigin, String)
patRecCtors (PRec c org fields _) = (org, c) :: flatMap recFieldCtors fields
patRecCtors (PCon _ _ ps) = flatMap patRecCtors ps
patRecCtors (PCons h t) = patRecCtors h ++ patRecCtors t
patRecCtors (PTuple ps) = flatMap patRecCtors ps
patRecCtors (PList ps) = flatMap patRecCtors ps
patRecCtors (POr ps) = flatMap patRecCtors ps
patRecCtors (PAs _ _ _ p) = patRecCtors p
patRecCtors (PAnn p _ | PLoc _ p) = patRecCtors p
patRecCtors (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = []

recFieldCtors : RecPatField -> List (TyConOrigin, String)
recFieldCtors (RecPatField _ _ _ mPat) = match mPat
  Some p => patRecCtors p
  None => []

checkGroupCovered : Oracle ->
  List (List Pat, Expr) ->
  List (DiagCode, String, Option Loc)
checkGroupCovered oracle clauses =
  let arity = groupArity clauses
  let rows = totalClauseRows oracle clauses
  let query = [desugarPat oracle (PTuple (replicate arity PWild))]
  if useful
    oracle
    (Some (tabKeyOf NsType OriginBuiltin (tupleCtorName arity)))
    rows
    query then
    [(WGuardInexhaustive, guardWarning, groupLoc clauses)]
  else
    []

-- Constructor-coverage check for a non-guarded multi-clause group.  Builds the
-- all-wildcard query and, when it is still useful (some value escapes every
-- clause), names the missing case via `usefulWitness`/`renderWitness` — the same
-- witness machinery the `match` path uses (typecheck.mdk's `nonExhaustiveMsg`).
checkGroupClauses : Oracle ->
  String ->
  List (List Pat, Expr) ->
  List (DiagCode, String, Option Loc)
checkGroupClauses oracle name clauses =
  let arity = groupArity clauses
  let rows = totalClauseRows oracle clauses
  let query = [desugarPat oracle (PTuple (replicate arity PWild))]
  if useful
    oracle
    (Some (tabKeyOf NsType OriginBuiltin (tupleCtorName arity)))
    rows
    query then
    [
      (
        WNonexhaustiveClauses,
        nonExhaustiveClausesMsg oracle name arity rows,
        groupLoc clauses,
      ),
    ]
  else
    []

-- Build the specialised message.  The clause params are packed into one tuple
-- column, so the witness is a single tuple pattern; for a one-param function we
-- unwrap it so the case reads `Blue`, not `(Blue)` (parity with `match`).  Falls
-- back to a wording that claims no missing case when the search for one gave up.
nonExhaustiveClausesMsg : Oracle -> String -> Int -> List (List Pat) -> String
nonExhaustiveClausesMsg oracle name arity rows =
  match (usefulWitness
    oracle
    (Some (tabKeyOf NsType OriginBuiltin (tupleCtorName arity)))
    rows
    1)
    Some (w :: _) =>
      let spelled = respelledWitness oracle w
      let witnessStr = renderClauseWitness arity spelled
      let hint = "add a `\{name} \{renderClauseParams spelled} = ...` clause"
      "Warning: non-exhaustive clauses of `\{name}`: missing `\{witnessStr}`; \{hint}"
    _ =>
      "Warning: the clauses of `\{name}` overlap in too many ways to check that they cover every value; add a clause that takes any argument"

-- [w] with each constructor as the module under check spells it, for a message
-- alone: a spelling is no key.
export
respelledWitness : Oracle -> Pat -> Pat
respelledWitness oracle (PCon c org args) =
  PCon (oracle.keySpelling c) org (map (respelledWitness oracle) args)
-- A witness holds only constructors and wildcards.
-- lint-disable-next-line rule-walker-wildcard
respelledWitness _ p = p

-- Arity-1 witnesses are a 1-tuple wrapper around the single missing pattern;
-- unwrap so the rendered case is the bare pattern.  Higher arities render as the
-- tuple across all columns.
renderClauseWitness : Int -> Pat -> String
renderClauseWitness 1 (PCon _ _ (inner :: _)) = renderWitness inner
renderClauseWitness _ w = renderWitness w

-- The parameters of a clause that takes the witness: the tuple's parts as a clause writes
-- them.
renderClauseParams : Pat -> String
renderClauseParams w = joinWith " " (map (renderWit True) (ctorArgs w))

-- Per-group loc: the first clause body carries the parser's `ELoc` wrapper.
-- A guarded clause's body is the `EGuards` node itself — it carries no `Loc` of
-- its own (the parser never wraps `EGuards [...]`/`arms` with `located`), so
-- recover a representative span by drilling into its arms: the first arm whose
-- body or guard condition carries an `ELoc`/`EDoOrigin` wrapper (#99).
groupLoc : List (List Pat, Expr) -> Option Loc
groupLoc [] = None
groupLoc ((_, body) :: _) = clauseBodyLoc body

clauseBodyLoc : Expr -> Option Loc
clauseBodyLoc (ELoc l _) = Some l
clauseBodyLoc (EDoOrigin l _) = Some l
clauseBodyLoc (EGuards arms) = guardArmsLoc arms
clauseBodyLoc _ = None

-- The span of [e], or of its leftmost operand when it is an operator's
-- application, which has none of its own.
leftmostLoc : Expr -> Option Loc
leftmostLoc (EBinOp _ l _ _) = leftmostLoc l
leftmostLoc (EInfix _ l _) = leftmostLoc l
leftmostLoc (EApp f _) = leftmostLoc f
leftmostLoc e = clauseBodyLoc e

guardArmsLoc : List GuardArm -> Option Loc
guardArmsLoc [] = None
-- Not an `orElse` staircase: the last probe is this function's own recursion, and
-- `orElse` is eager, so the rewrite would walk every remaining arm even when the
-- first arm already carries the location.
guardArmsLoc ((GuardArm guards body) :: rest) = match clauseBodyLoc body
  Some l => Some l
  None => match guardCondsLoc guards
    Some l => Some l
    None => guardArmsLoc rest

guardCondsLoc : List Guard -> Option Loc
guardCondsLoc [] = None
guardCondsLoc ((GBool e) :: rest) = match clauseBodyLoc e
  Some l => Some l
  None => guardCondsLoc rest
guardCondsLoc ((GBind _ e) :: rest) = match clauseBodyLoc e
  Some l => Some l
  None => guardCondsLoc rest

holdsRejectedCtor : Oracle -> Pat -> Bool
holdsRejectedCtor oracle (PCon c _ ps) =
  oracle.rejectedCtor c || anyList (holdsRejectedCtor oracle) ps
holdsRejectedCtor oracle (PRec c _ fields _) =
  oracle.rejectedCtor c || anyList (recFieldHoldsRejected oracle) fields
holdsRejectedCtor oracle (PCons h t) =
  holdsRejectedCtor oracle h || holdsRejectedCtor oracle t
holdsRejectedCtor oracle (PTuple ps) = anyList (holdsRejectedCtor oracle) ps
holdsRejectedCtor oracle (PList ps) = anyList (holdsRejectedCtor oracle) ps
holdsRejectedCtor oracle (POr ps) = anyList (holdsRejectedCtor oracle) ps
holdsRejectedCtor oracle (PAs _ _ _ p) = holdsRejectedCtor oracle p
holdsRejectedCtor oracle (PAnn p _ | PLoc _ p) = holdsRejectedCtor oracle p
holdsRejectedCtor _ (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = False

recFieldHoldsRejected : Oracle -> RecPatField -> Bool
recFieldHoldsRejected oracle (RecPatField _ _ _ (Some p)) =
  holdsRejectedCtor oracle p
recFieldHoldsRejected _ _ = False

groupArity : List (List Pat, Expr) -> Int
groupArity [] = 0
groupArity (c :: _) = listLen (clausePats c)

-- one matrix row per non-falling-through clause (its params wrapped as a tuple)
totalClauseRows : Oracle -> List (List Pat, Expr) -> List (List Pat)
totalClauseRows _ [] = []
totalClauseRows oracle (c :: rest)
  | clauseGuardsTotal oracle c =
    [desugarPat oracle (PTuple (clausePats c))] :: totalClauseRows oracle rest
  | otherwise = totalClauseRows oracle rest

-- ── group same-name (name, clause) pairs, first-seen order ────────────────
-- Keeps the group NAME (the constructor-coverage message names the function),
-- and each group's clauses in source order.
--
-- O(n log n): one pass buckets clauses by name in an OrdMap (each bucket
-- accumulated front-first, hence `reverseL` on read-back) and records first-seen
-- names via O(log n) membership; a second pass reads each name's bucket back out.
-- `check` runs this over every top-level DFunDef of the module, twice (via
-- analyzeFrom and via runCheck), so a list scan per name is quadratic in the
-- module.
groupByName : List (String, (List Pat, Expr)) ->
  List (String, List (List Pat, Expr))
groupByName items =
  let buckets = bucketClauses items omEmpty
  map (n => (n, reverseL (bucketFor n buckets))) (firstSeenNames items omEmpty)

-- A clause group keyed by function name (the bucket map groupByName folds into).
type ClauseBuckets = OrdMap (List (List Pat, Expr))

-- Accumulate each clause under its name, newest-first (so one cons per item).
bucketClauses : List (String, (List Pat, Expr)) ->
  ClauseBuckets ->
  ClauseBuckets
bucketClauses [] acc = acc
bucketClauses ((n, c) :: rest) acc =
  bucketClauses rest (omInsert n (c :: bucketFor n acc) acc)

bucketFor : String -> ClauseBuckets -> List (List Pat, Expr)
bucketFor n acc = match omLookup n acc
  Some cs => cs
  None => []

firstSeenNames : List (String, (List Pat, Expr)) -> OrdMap Unit -> List String
firstSeenNames [] _ = []
firstSeenNames ((n, _) :: rest) seen
  | omHasKey n seen = firstSeenNames rest seen
  | otherwise = n :: firstSeenNames rest (omInsert n () seen)

-- ── collect where-group (ELetGroup) clause groups from an expr tree ────────
letGroupWarnings : Oracle -> Expr -> List (DiagCode, String, Option Loc)
letGroupWarnings oracle body =
  flatMap (checkLetBind oracle) (collectLetBinds body)

checkLetBind : Oracle -> LetBind -> List (DiagCode, String, Option Loc)
checkLetBind oracle (LetBind name funclauses site _) =
  map
    (locatedAt (_ => Some site))
    (checkGroup oracle name (map funClauseToClause funclauses))

funClauseToClause : FunClause -> (List Pat, Expr)
funClauseToClause (FunClause pats body) = (pats, body)

-- every LetBind from every ELetGroup anywhere in the tree (recurses into
-- clause bodies and the result expr)
export
collectLetBinds : Expr -> List LetBind
collectLetBinds (ELetGroup binds body) =
  binds ++ flatMap collectLetBindInner binds ++ collectLetBinds body
collectLetBinds (EApp a b) = collectLetBinds a ++ collectLetBinds b
collectLetBinds (ELam _ b) = collectLetBinds b
collectLetBinds (ELet _ _ _ e1 e2) = collectLetBinds e1 ++ collectLetBinds e2
collectLetBinds (EMatch e0 arms) =
  collectLetBinds e0 ++ flatMap collectArmBinds arms
collectLetBinds (EIf c t el) =
  collectLetBinds c ++ collectLetBinds t ++ collectLetBinds el
collectLetBinds (EBinOp _ a b _) = collectLetBinds a ++ collectLetBinds b
collectLetBinds (EUnOp _ a _) = collectLetBinds a
collectLetBinds (EInfix _ a b) = collectLetBinds a ++ collectLetBinds b
collectLetBinds (EFieldAccess e0 _ _) = collectLetBinds e0
collectLetBinds (ERecordCreate _ _ fs) = flatMap fieldAssignBinds fs
collectLetBinds (ERecordUpdate e0 fs _) =
  collectLetBinds e0 ++ flatMap fieldAssignBinds fs
collectLetBinds (EVariantUpdate _ _ e0 fs) =
  collectLetBinds e0 ++ flatMap fieldAssignBinds fs
collectLetBinds (EArrayLit es) = flatMap collectLetBinds es
collectLetBinds (EListLit es) = flatMap collectLetBinds es
collectLetBinds (ETuple es) = flatMap collectLetBinds es
collectLetBinds (EIndex e0 i) = collectLetBinds e0 ++ collectLetBinds i
collectLetBinds (ERangeList lo hi _) = collectLetBinds lo ++ collectLetBinds hi
collectLetBinds (ERangeArray lo hi _) = collectLetBinds lo ++ collectLetBinds hi
collectLetBinds (ESlice e0 lo hi _) =
  collectLetBinds e0 ++ collectLetBinds lo ++ collectLetBinds hi
collectLetBinds (EBlock stmts) = flatMap doStmtBinds stmts
collectLetBinds (EDo _ stmts) = flatMap doStmtBinds stmts
collectLetBinds (EAnnot e0 _) = collectLetBinds e0
collectLetBinds (EStringInterp parts) = flatMap interpBinds parts
collectLetBinds (EGuards arms) = flatMap guardArmBinds arms
collectLetBinds (ESection (SecRight _ e0 _)) = collectLetBinds e0
collectLetBinds (ESection (SecLeft e0 _ _)) = collectLetBinds e0
collectLetBinds (ELoc _ e) = collectLetBinds e
collectLetBinds (EDoOrigin _ e) = collectLetBinds e
collectLetBinds (EHeadAnnot e0 _) = collectLetBinds e0
collectLetBinds (EMapLit _ kvs) =
  flatMap (kv => collectLetBinds (fst kv) ++ collectLetBinds (snd kv)) kvs
collectLetBinds (ESetLit _ es) = flatMap collectLetBinds es
collectLetBinds (ELit _ | EVar _ | EAsPat _ _ | EOrPat _ | ESection (SecBare _ _) | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  []

collectLetBindInner : LetBind -> List LetBind
collectLetBindInner (LetBind _ funclauses _ _) =
  flatMap funClauseBinds funclauses

funClauseBinds : FunClause -> List LetBind
funClauseBinds (FunClause _ body) = collectLetBinds body

collectArmBinds : Arm -> List LetBind
collectArmBinds (Arm _ gs body) = flatMap guardBinds gs ++ collectLetBinds body

guardBinds : Guard -> List LetBind
guardBinds (GBool e) = collectLetBinds e
guardBinds (GBind _ e) = collectLetBinds e

guardArmBinds : GuardArm -> List LetBind
guardArmBinds (GuardArm gs body) = flatMap guardBinds gs ++ collectLetBinds body

fieldAssignBinds : FieldAssign -> List LetBind
fieldAssignBinds (FieldAssign _ e) = collectLetBinds e

doStmtBinds : DoStmt -> List LetBind
doStmtBinds (DoExpr e) = collectLetBinds e
doStmtBinds (DoBind _ e) = collectLetBinds e
doStmtBinds (DoLet _ _ _ e _) = collectLetBinds e
doStmtBinds (DoAssign _ e) = collectLetBinds e

interpBinds : InterpPart -> List LetBind
interpBinds (InterpStr _) = []
interpBinds (InterpExpr e) = collectLetBinds e

-- ── top-level entry ───────────────────────────────────────────────────────
-- `checkGuardExhaustivenessWith bound oracleDecls checkDecls` builds the constructor
-- oracle from `oracleDecls` (a SUPERSET — runtime + core + every loaded module)
-- while only CHECKING the function groups in `checkDecls` (the target module).
-- `bound` asks whether the checked module binds `otherwise`, so a guard spelled
-- `otherwise` is not the prelude's `True`; the pass has no scope to decide it
-- itself, and importing the scope walkers here would widen every typechecker
-- module's import closure.  `rejected` asks whether resolve rejected a
-- constructor spelling in the checked module, for the same reason.
-- The superset lets the multi-clause path see IMPORTED ADTs
-- (`Expr`/`Decl`/`Result`/…) and stop false-flagging exhaustive functions over
-- them.  Each warning carries an optional per-group loc.
--
-- This pass runs before resolve, so a pattern has a spelling and no declaring
-- module.  `oracleDecls` therefore spells an alias import's constructors `A.C` and
-- names each decl's module (`resolve.importedCtorDeclsStep`): `withSpellings` reads
-- a pattern's key from them.  `checkDecls` comes first because a module's own
-- declaration of a spelling answers over an imported one.
export
checkGuardExhaustivenessWith : (Unit -> Bool) ->
  (String -> Bool) ->
  List Decl ->
  List Decl ->
  List (DiagCode, String, Option Loc)
checkGuardExhaustivenessWith bound rejected oracleDecls checkDecls =
  stageBump "exhaust.guards"
  let decls = checkDecls ++ oracleDecls
  let oracle = { withSpellings decls (buildOracle (map keyedByName decls)) |
    otherwiseBound = bound,
    rejectedCtor = rejected,
  }
  let split = splitNames (flatMap declRunName checkDecls)
  flatMap
      ((name, clauses) =>
        checkGroup oracle name clauses
          |> inOneRun split name
          |> map (locatedAt (_ => topBindingSite name checkDecls)))
      (groupByName (topFunDefClauses checkDecls))
    ++ flatMap (declBodyWarnings oracle) checkDecls

-- The names whose clauses [runs] holds in more than one run, [runs] being the name
-- each declaration gives a clause of and `None` for one that gives none.
splitNames : List (Option String) -> OrdMap Unit
splitNames runs = go None omEmpty omEmpty runs
  where
    go _ _ split [] = split
    go _ seen split (None :: rest) = go None seen split rest
    go prev seen split ((Some n) :: rest) =
      let again = prev /= Some n && omHasKey n seen
      go
        (Some n)
        (omInsert n () seen)
        (if again then omInsert n () split else split)
        rest

declRunName : Decl -> List (Option String)
declRunName (DFunDef _ n _ _ _ _) = [Some n]
declRunName (DLetGroup _ binds) = map ((LetBind n _ _ _) => Some n) binds
declRunName (DAttrib _ d) = declRunName d
declRunName _ = [None]

-- [warnings] of the group [name].  One whose clauses stand apart is two
-- definitions, which is resolve's error, so none of them is an unreachable clause
-- of the other.
inOneRun : OrdMap Unit ->
  String ->
  List (DiagCode, String, Option Loc) ->
  List (DiagCode, String, Option Loc)
inOneRun split name warnings
  | omHasKey name split =
    filter ((code, _, _) => code /= WUnreachableClause) warnings
  | otherwise = warnings

-- [oracle] reading a pattern's constructor by the spelling a decl of [decls] gives
-- it, the first decl of a spelling answering.  A constructor of several spellings
-- is written back by the first that denotes it.
withSpellings : List Decl -> Oracle -> Oracle
withSpellings decls oracle =
  let pairs =
    flatMap declSpellings (filter hasConstructors (map bareDecl decls))
  let keys = oracleMap pairs
  let denoting = filter ((s, k) => omLookup s keys == Some k) pairs
  let spellings = oracleMap (map ((s, k) => (k, s)) denoting)
  { oracle |
    spelledKeys = keys,
    keySpelling = k => optionOr k (omLookup k spellings),
  }

-- (spelling, key) for each constructor of [d].
declSpellings : Decl -> List (String, String)
declSpellings (DData { dataOrigin, dataCtors, ... }) =
  map
    (v =>
      (variantName v, ctorKey dataOrigin (declaredCtorName (variantName v))))
    dataCtors
declSpellings (DNewtype { newtypeOrigin, newtypeCtor, ... }) =
  [(newtypeCtor, ctorKey newtypeOrigin (declaredCtorName newtypeCtor))]
-- `hasConstructors` keeps no other declaration.
-- lint-disable-next-line rule-walker-wildcard
declSpellings _ = []

-- The name a constructor spelled [c], through an alias or not, is declared under.
declaredCtorName : String -> String
declaredCtorName c = optionOr c (last (splitOnChar '.' c))

-- [d] with its constructors under their declared names.
keyedByName : Decl -> Decl
keyedByName (d@(DData { dataCtors, ... })) = DData { d |
  dataCtors = map ((Variant n p) => Variant (declaredCtorName n) p) dataCtors,
}
keyedByName (d@(DNewtype { newtypeCtor, ... })) =
  DNewtype { d | newtypeCtor = declaredCtorName newtypeCtor }
keyedByName (DAttrib attrs d) = DAttrib attrs (keyedByName d)
-- No other declaration declares a constructor.
-- lint-disable-next-line rule-walker-wildcard
keyedByName d = d

-- A method's group.  Its clauses have no name token of their own to report at.
checkNamedGroup : Oracle ->
  (String, List (List Pat, Expr)) ->
  List (DiagCode, String, Option Loc)
checkNamedGroup oracle (name, clauses) =
  map
    (locatedAt (_ => findMap clauseLoc clauses))
    (checkGroup oracle name clauses)

-- The span of a clause's first located pattern, or of the start of its body.
clauseLoc : (List Pat, Expr) -> Option Loc
clauseLoc (pats, body) =
  orElseLoc (findMap patLoc pats) (leftmostLoc (underWhere body))

-- Back-compat: build the oracle from the checked decls only (the historical
-- entry-only oracle) and drop the loc channel to a plain message list.
export
checkGuardExhaustiveness : List Decl -> List String
checkGuardExhaustiveness prog =
  map
    warningMessage
    (checkGuardExhaustivenessWith otherwiseUnbound (_ => False) prog prog)

warningMessage : (DiagCode, String, Option Loc) -> String
warningMessage (_, msg, _) = msg

export
topFunDefClauses : List Decl -> List (String, (List Pat, Expr))
topFunDefClauses [] = []
topFunDefClauses ((DFunDef _ n pats body _ _) :: rest) =
  (n, (pats, body)) :: topFunDefClauses rest
-- Each top-level `let rec` line is a group of one clause; a run of lines for
-- one name is one function, as a run of plain clauses is.
topFunDefClauses ((DLetGroup _ binds) :: rest) =
  flatMap letBindClauses binds ++ topFunDefClauses rest
topFunDefClauses ((DAttrib _ d) :: rest) = topFunDefClauses (d :: rest)
topFunDefClauses (_ :: rest) = topFunDefClauses rest

letBindClauses : LetBind -> List (String, (List Pat, Expr))
letBindClauses (LetBind n clauses _ _) =
  map (c => (n, funClauseToClause c)) clauses

-- The name token of the first top-level clause of [name].
topBindingSite : String -> List Decl -> Option Loc
topBindingSite name decls = findMap (bindingSite name << bareDecl) decls

bindingSite : String -> Decl -> Option Loc
bindingSite name (DFunDef _ n _ _ site _)
  | n == name = Some site
bindingSite name (DLetGroup _ binds) =
  map
    ((LetBind _ _ site _) => site)
    (find ((LetBind n _ _ _) => n == name) binds)
bindingSite _ _ = None

-- [warning], at [site] when nothing in the clause it is about has a span.
locatedAt : (Unit -> Option Loc) ->
  (DiagCode, String, Option Loc) ->
  (DiagCode, String, Option Loc)
locatedAt site (code, msg, None) = (code, msg, site ())
locatedAt _ warning = warning

declBodyWarnings : Oracle -> Decl -> List (DiagCode, String, Option Loc)
declBodyWarnings oracle (DFunDef _ _ _ body _ _) = letGroupWarnings oracle body
declBodyWarnings oracle (DLetGroup _ binds) =
  flatMap (checkLetBind oracle) (flatMap collectLetBindInner binds)
declBodyWarnings oracle (DImpl { methods, ... }) =
  let clauses = implClauses methods
  let split = splitNames (map (c => Some (fst c)) clauses)
  flatMap
      ((name, cs) => checkNamedGroup oracle (name, cs) |> inOneRun split name)
      (groupByName clauses)
    ++ flatMap (implMethodBodyWarnings oracle) methods
declBodyWarnings oracle (DInterface { methods, ... }) =
  flatMap (checkNamedGroup oracle) (groupByName (ifaceDefaultClauses methods))
    ++ flatMap (ifaceMethodWarnings oracle) methods
declBodyWarnings oracle (DProp _ _ _ _ body) = letGroupWarnings oracle body
declBodyWarnings oracle (DTest _ _ _ body) = letGroupWarnings oracle body
declBodyWarnings oracle (DAttrib _ d) = declBodyWarnings oracle d
declBodyWarnings _ _ = []

implClauses : List ImplMethod -> List (String, (List Pat, Expr))
implClauses [] = []
implClauses ((ImplMethod n pats body) :: rest) =
  (n, (pats, body)) :: implClauses rest

-- Every clause of a default is one (name, clause) row; rows sharing a name group as clauses.
ifaceDefaultClauses : List IfaceMethod -> List (String, (List Pat, Expr))
ifaceDefaultClauses [] = []
ifaceDefaultClauses ((IfaceMethod n _ (Some (MethodDefault clauses)) _) :: rest) =
  map (c => (n, funClauseToClause c)) clauses ++ ifaceDefaultClauses rest
ifaceDefaultClauses (_ :: rest) = ifaceDefaultClauses rest

implMethodBodyWarnings : Oracle ->
  ImplMethod ->
  List (DiagCode, String, Option Loc)
implMethodBodyWarnings oracle (ImplMethod _ _ body) =
  letGroupWarnings oracle body

ifaceMethodWarnings : Oracle ->
  IfaceMethod ->
  List (DiagCode, String, Option Loc)
ifaceMethodWarnings _ (IfaceMethod _ _ None _) = []
ifaceMethodWarnings oracle (IfaceMethod _ _ (Some (MethodDefault clauses)) _) =
  flatMap (c => letGroupWarnings oracle (snd (funClauseToClause c))) clauses

-- one warning per line (the harness sorts); oracle built from a superset of decls
export
exhaustToLinesWith : (Unit -> Bool) -> List Decl -> List Decl -> String
exhaustToLinesWith bound oracleDecls checkDecls =
  joinNl
    (map
      warningMessage
      (checkGuardExhaustivenessWith bound (_ => False) oracleDecls checkDecls))

-- entry-only oracle (self-contained single file: no imports available)
export
exhaustToLines : List Decl -> String
exhaustToLines prog = exhaustToLinesWith otherwiseUnbound prog prog
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "exhaust_search") ((mem "Search" false) (mem "newSearch" false) (mem "searchSpent" false) (mem "searchUseful" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("frontend" "ast") ((mem "patHasOr" false) (mem "patLoc" false) (mem "orElseLoc" false) (mem "variantName" false) (mem "variantArity" false) (mem "fieldName" false) (mem "Lit" true) (mem "Loc" false) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "bareDecl" false) (mem "Ns" true) (mem "TyConOrigin" true) (mem "TabKey" true) (mem "tabKeyOf" false) (mem "tabKeyName" false) (mem "identityName" false) (mem "ifaceIdentity" false) (mem "guardMissName" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "indexed" false) (mem "last" false) (mem "replicate" false) (mem "reverse" false) (mem "take" false) (mem "updateAt" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "listLen" false) (mem "reverseL" false) (mem "joinNl" false) (mem "joinWith" false) (mem "splitOnChar" false))))
(DTypeSig true "tupleCtorName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleCtorName" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "__tuple")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "__"))))
(DTypeSig false "tupleArityOfName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleArityOfName" ((PVar "c")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "c"))) (DoExpr (EApp (EApp (EVar "tupleArityCheck") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))))))
(DTypeSig false "tupleArityCheck" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tupleArityCheck" ((PVar "cs") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 9))) (EApp (EVar "charsPrefixTuple") (EVar "cs"))) (EApp (EApp (EVar "charsSuffixUnder") (EVar "cs")) (EVar "n"))) (EApp (EApp (EApp (EVar "parseDigits") (EVar "cs")) (ELit (LInt 7))) (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charsPrefixTuple" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "charsPrefixTuple" ((PVar "cs")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "_"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 1))) (EVar "cs")) (ELit (LChar "_")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 2))) (EVar "cs")) (ELit (LChar "t")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 3))) (EVar "cs")) (ELit (LChar "u")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 4))) (EVar "cs")) (ELit (LChar "p")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 5))) (EVar "cs")) (ELit (LChar "l")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 6))) (EVar "cs")) (ELit (LChar "e")))))
(DTypeSig false "charsSuffixUnder" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "charsSuffixUnder" ((PVar "cs") (PVar "n")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "_"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "_")))))
(DTypeSig false "parseDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "parseDigits" ((PVar "cs") (PVar "start") (PVar "end")) (EApp (EApp (EApp (EApp (EApp (EVar "parseDigitsGo") (EVar "cs")) (EVar "start")) (EVar "end")) (ELit (LInt 0))) (EVar "False")))
(DTypeSig false "parseDigitsGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "parseDigitsGo" ((PVar "cs") (PVar "i0") (PVar "end") (PVar "acc0") (PVar "seen0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc") (PVar "seen")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EIf (EVar "seen") (EApp (EVar "Some") (EVar "acc")) (EVar "None")) (EIf (EApp (EVar "isDigitC") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EApp (EVar "digitVal") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))) (EVar "True")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0")) (EVar "seen0"))))
(DTypeSig false "isDigitC" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigitC" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig false "digitVal" (TyFun (TyCon "Char") (TyCon "Int")))
(DFunDef false "digitVal" ((PVar "c")) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (EApp (EVar "charCode") (ELit (LChar "0")))))
(DTypeSig true "ctorKey" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ctorKey" ((PCon "OriginModule" (PVar "m")) (PVar "name")) (EApp (EApp (EVar "ifaceIdentity") (EApp (EVar "OriginModule") (EVar "m"))) (EVar "name")))
(DFunDef false "ctorKey" (PWild (PVar "name")) (EVar "name"))
(DTypeSig false "patCtorKey" (TyFun (TyCon "Oracle") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "patCtorKey" ((PVar "oracle") (PCon "OriginUnresolved") (PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "spelledKeys"))))
(DFunDef false "patCtorKey" (PWild (PVar "origin") (PVar "c")) (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c")))
(DData Public "Oracle" () ((variant "Oracle" (ConNamed (field "typeCtors" (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "String")))) (field "ctorArity" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ctorFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ctorSiblings" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "scanOr" (TyCon "Bool")) (field "search" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Search")))) (field "stepsLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "otherwiseBound" (TyFun (TyCon "Unit") (TyCon "Bool"))) (field "rejectedCtor" (TyFun (TyCon "String") (TyCon "Bool"))) (field "spelledKeys" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "keySpelling" (TyFun (TyCon "String") (TyCon "String")))))) ())
(DTypeSig true "otherwiseUnbound" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "otherwiseUnbound" ((PLit LUnit)) (EVar "False"))
(DTypeSig false "builtinOracleCache" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Oracle"))))
(DFunDef false "builtinOracleCache" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "builtinOracle" (TyFun (TyCon "Unit") (TyCon "Oracle")))
(DFunDef false "builtinOracle" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "builtinOracleCache")) (arm (PCon "Some" (PVar "oracle")) () (EVar "oracle")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "oracle") (EApp (EVar "buildOracle") (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "builtinOracleCache")) (EApp (EVar "Some") (EVar "oracle")))) (DoExpr (EVar "oracle"))))))
(DTypeSig true "buildOracle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Oracle")))
(DFunDef false "buildOracle" ((PVar "decls")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "exhaust.oracle")))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "filter") (EVar "hasConstructors")) (EApp (EApp (EVar "map") (EVar "bareDecl")) (EVar "decls")))) (DoExpr (ERecordCreate "Oracle" ((fa "typeCtors" (EApp (EApp (EVar "addAbsentTab") (EVar "Map.empty")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataTypeCtors") (EVar "d")) (EApp (EVar "newtypeTypeCtors") (EVar "d"))))) (EVar "prog")) (EVar "builtinTypeCtors")))) (fa "ctorArity" (EApp (EVar "oracleMap") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataArity") (EVar "d")) (EApp (EVar "newtypeArity") (EVar "d"))))) (EVar "prog")) (EVar "builtinArity")))) (fa "ctorFields" (EApp (EVar "oracleMap") (EApp (EApp (EVar "flatMap") (EVar "dataCtorFields")) (EVar "prog")))) (fa "ctorSiblings" (EApp (EVar "oracleMap") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataSiblings") (EVar "d")) (EApp (EVar "newtypeSiblings") (EVar "d"))))) (EVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "rowSiblings")) (EVar "builtinTypeCtors"))))) (fa "scanOr" (EVar "True")) (fa "search" (EApp (EVar "Ref") (EVar "None"))) (fa "stepsLeft" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "otherwiseBound" (EVar "otherwiseUnbound")) (fa "rejectedCtor" (ELam (PWild) (EVar "False"))) (fa "spelledKeys" (EVar "omEmpty")) (fa "keySpelling" (EVar "identity")))))))
(DTypeSig false "hasConstructors" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "hasConstructors" ((PRec "DData" () false)) (EVar "True"))
(DFunDef false "hasConstructors" ((PRec "DNewtype" () false)) (EVar "True"))
(DFunDef false "hasConstructors" (PWild) (EVar "False"))
(DData Abstract "OracleAcc" () ((variant "OracleAcc" (ConNamed (field "oaTypeCtors" (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "String")))) (field "oaArity" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "oaFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "oaSiblings" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig true "oracleAccEmpty" (TyCon "OracleAcc"))
(DFunDef false "oracleAccEmpty" () (ERecordCreate "OracleAcc" ((fa "oaTypeCtors" (EVar "Map.empty")) (fa "oaArity" (EVar "omEmpty")) (fa "oaFields" (EVar "omEmpty")) (fa "oaSiblings" (EVar "omEmpty")))))
(DTypeSig true "oracleAccExtend" (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "OracleAcc"))))
(DFunDef false "oracleAccExtend" ((PVar "acc") (PVar "ds")) (ERecordCreate "OracleAcc" ((fa "oaTypeCtors" (EApp (EApp (EVar "addAbsentTab") (EFieldAccess (EVar "acc") "oaTypeCtors")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataTypeCtors") (EVar "d")) (EApp (EVar "newtypeTypeCtors") (EVar "d"))))) (EVar "ds")))) (fa "oaArity" (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaArity")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataArity") (EVar "d")) (EApp (EVar "newtypeArity") (EVar "d"))))) (EVar "ds")))) (fa "oaFields" (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaFields")) (EApp (EApp (EVar "flatMap") (EVar "dataCtorFields")) (EVar "ds")))) (fa "oaSiblings" (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaSiblings")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataSiblings") (EVar "d")) (EApp (EVar "newtypeSiblings") (EVar "d"))))) (EVar "ds")))))))
(DTypeSig false "addAbsent" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "addAbsent" ((PVar "m") (PList)) (EVar "m"))
(DFunDef false "addAbsent" ((PVar "m") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "m")) (EApp (EApp (EVar "addAbsent") (EVar "m")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "addAbsent") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EVar "m"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addAbsentTab" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "a"))) (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyVar "a")))))
(DFunDef false "addAbsentTab" ((PVar "m") (PList)) (EVar "m"))
(DFunDef false "addAbsentTab" ((PVar "m") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "Map.has") (EVar "k")) (EVar "m")) (EApp (EApp (EVar "addAbsentTab") (EVar "m")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "addAbsentTab") (EApp (EApp (EApp (EVar "Map.insert") (EVar "k")) (EVar "v")) (EVar "m"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "buildOracleOver" (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Oracle"))))
(DFunDef false "buildOracleOver" ((PVar "acc") (PVar "front")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "exhaust.oracle")))) (DoExpr (ERecordCreate "Oracle" ((fa "typeCtors" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "row")) (EApp (EApp (EApp (EVar "Map.insert") (EApp (EVar "fst") (EVar "row"))) (EApp (EVar "snd") (EVar "row"))) (EVar "m")))) (EApp (EApp (EVar "addAbsentTab") (EFieldAccess (EVar "acc") "oaTypeCtors")) (EVar "builtinTypeCtors"))) (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataTypeCtors") (EVar "d")) (EApp (EVar "newtypeTypeCtors") (EVar "d"))))) (EVar "front"))))) (fa "ctorArity" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataArity") (EVar "d")) (EApp (EVar "newtypeArity") (EVar "d"))))) (EVar "front")))) (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaArity")) (EVar "builtinArity")))) (fa "ctorFields" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (EVar "dataCtorFields")) (EVar "front")))) (EFieldAccess (EVar "acc") "oaFields"))) (fa "ctorSiblings" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataSiblings") (EVar "d")) (EApp (EVar "newtypeSiblings") (EVar "d"))))) (EVar "front")))) (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaSiblings")) (EApp (EApp (EVar "flatMap") (EVar "rowSiblings")) (EVar "builtinTypeCtors"))))) (fa "scanOr" (EVar "True")) (fa "search" (EApp (EVar "Ref") (EVar "None"))) (fa "stepsLeft" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "otherwiseBound" (EVar "otherwiseUnbound")) (fa "rejectedCtor" (ELam (PWild) (EVar "False"))) (fa "spelledKeys" (EVar "omEmpty")) (fa "keySpelling" (EVar "identity")))))))
(DTypeSig true "oracleForPats" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Oracle"))))
(DFunDef false "oracleForPats" ((PVar "oracle") (PVar "pats")) (ERecordUpdate (EVar "oracle") ((fa "scanOr" (EApp (EApp (EVar "anyList") (EVar "patHasOr")) (EVar "pats"))) (fa "search" (EApp (EVar "Ref") (EVar "None"))))))
(DTypeSig false "oracleMap" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "oracleMap" ((PVar "pairs")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "omEmpty")))
(DTypeSig false "builtinTypeCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "builtinTypeCtors" () (EListLit (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (ELit (LString "Bool"))) (EListLit (ELit (LString "True")) (ELit (LString "False")))) (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (ELit (LString "List"))) (EListLit (EVar "listConsCtor") (EVar "listNilCtor"))) (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (ELit (LString "Unit"))) (EListLit (EVar "unitCtor")))))
(DTypeSig false "listNilCtor" (TyCon "String"))
(DFunDef false "listNilCtor" () (ELit (LString "[]")))
(DTypeSig false "listConsCtor" (TyCon "String"))
(DFunDef false "listConsCtor" () (ELit (LString "::")))
(DTypeSig false "unitCtor" (TyCon "String"))
(DFunDef false "unitCtor" () (ELit (LString "()")))
(DTypeSig false "builtinArity" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "builtinArity" () (EListLit (ETuple (ELit (LString "True")) (ELit (LInt 0))) (ETuple (ELit (LString "False")) (ELit (LInt 0))) (ETuple (EVar "listConsCtor") (ELit (LInt 2))) (ETuple (EVar "listNilCtor") (ELit (LInt 0))) (ETuple (EVar "unitCtor") (ELit (LInt 0)))))
(DTypeSig false "dataTypeCtors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dataTypeCtors" ((PRec "DData" ((rf "dataName" (PVar "tyname")) (rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EListLit (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "tyname")) (EApp (EApp (EVar "variantKeys") (EVar "origin")) (EVar "variants")))))
(DFunDef false "dataTypeCtors" (PWild) (EListLit))
(DTypeSig false "variantKeys" (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "variantKeys" ((PVar "origin")) (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EApp (EVar "variantName") (EVar "v"))))))
(DTypeSig false "dataSiblings" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dataSiblings" ((PRec "DData" ((rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "variantKeys") (EVar "origin")) (EVar "variants"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "keys")))) (EVar "keys")))))
(DFunDef false "dataSiblings" (PWild) (EListLit))
(DTypeSig false "newtypeSiblings" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "newtypeSiblings" ((PRec "DNewtype" ((rf "newtypeOrigin" (PVar "origin")) (rf "newtypeCtor" (PVar "c"))) false)) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c"))) (DoExpr (EListLit (ETuple (EVar "key") (EListLit (EVar "key")))))))
(DFunDef false "newtypeSiblings" (PWild) (EListLit))
(DTypeSig false "rowSiblings" (TyFun (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rowSiblings" ((PTuple PWild (PVar "names"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "names")))) (EVar "names")))
(DTypeSig false "dataArity" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "dataArity" ((PRec "DData" ((rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBlock (DoLet false false (PTuple (PVar "name") (PVar "arity")) (EApp (EVar "variantArity") (EVar "v"))) (DoExpr (ETuple (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "name")) (EVar "arity")))))) (EVar "variants")))
(DFunDef false "dataArity" (PWild) (EListLit))
(DTypeSig false "newtypeTypeCtors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "newtypeTypeCtors" ((PRec "DNewtype" ((rf "newtypeName" (PVar "tyname")) (rf "newtypeOrigin" (PVar "origin")) (rf "newtypeCtor" (PVar "c"))) false)) (EListLit (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "tyname")) (EListLit (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c"))))))
(DFunDef false "newtypeTypeCtors" (PWild) (EListLit))
(DTypeSig false "newtypeArity" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "newtypeArity" ((PRec "DNewtype" ((rf "newtypeOrigin" (PVar "origin")) (rf "newtypeCtor" (PVar "c"))) false)) (EListLit (ETuple (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c")) (ELit (LInt 1)))))
(DFunDef false "newtypeArity" (PWild) (EListLit))
(DTypeSig false "dataCtorFields" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dataCtorFields" ((PRec "DData" ((rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EVar "flatMap") (EApp (EVar "variantCtorFields") (EVar "origin"))) (EVar "variants")))
(DFunDef false "dataCtorFields" (PWild) (EListLit))
(DTypeSig false "variantCtorFields" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "variantCtorFields" ((PVar "origin") (PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fs") PWild))) (EListLit (ETuple (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "n")) (EApp (EApp (EVar "map") (EVar "fieldName")) (EVar "fs")))))
(DFunDef false "variantCtorFields" (PWild PWild) (EListLit))
(DTypeSig false "oGetCtorFields" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oGetCtorFields" ((PVar "oracle") (PVar "c")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "ctorFields")))
(DTypeSig true "oGetCtors" (TyFun (TyCon "Oracle") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oGetCtors" ((PVar "oracle") (PVar "t")) (EMatch (EApp (EVar "tupleArityOfName") (EApp (EVar "tabKeyName") (EVar "t"))) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EListLit (EApp (EVar "tabKeyName") (EVar "t"))))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EVar "Map.get") (EVar "t")) (EFieldAccess (EVar "oracle") "typeCtors")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "oGetArity" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "oGetArity" ((PVar "oracle") (PVar "c")) (EMatch (EApp (EVar "tupleArityOfName") (EVar "c")) (arm (PCon "Some" (PVar "a")) () (EVar "a")) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "ctorArity"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "desugarPat" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "desugarPat" (PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "desugarPat" (PWild (PAs "p" (PCon "PVar" (PVar "name") PWild PWild))) (EIf (EBinOp "==" (EVar "name") (EVar "guardMissName")) (EVar "p") (EVar "PWild")))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PCon "LBool" (PCon "True")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "True"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PCon "LBool" (PCon "False")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "False"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PCon "LUnit"))) (EApp (EApp (EApp (EVar "PCon") (EVar "unitCtor")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EVar "tupleCtorName") (EApp (EVar "listLen") (EVar "ps")))) (EVar "OriginBuiltin")) (EApp (EApp (EVar "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "ps"))))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EApp (EApp (EVar "patCtorKey") (EVar "oracle")) (EVar "org")) (EVar "c"))) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "args"))))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "PCon") (EVar "listConsCtor")) (EVar "OriginBuiltin")) (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "h")) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "t")))))
(DFunDef false "desugarPat" (PWild (PCon "PList" (PList))) (EApp (EApp (EApp (EVar "PCon") (EVar "listNilCtor")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PList" (PCons (PVar "h") (PVar "rest")))) (EApp (EApp (EApp (EVar "PCon") (EVar "listConsCtor")) (EVar "OriginBuiltin")) (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "h")) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PList") (EVar "rest"))))))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p")))
(DFunDef false "desugarPat" ((PVar "oracle") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p")))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EApp (EApp (EApp (EApp (EVar "desugarRecPat") (EVar "oracle")) (EApp (EApp (EApp (EVar "patCtorKey") (EVar "oracle")) (EVar "org")) (EVar "name"))) (EVar "org")) (EVar "fields")))
(DFunDef false "desugarPat" (PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "POr" (PVar "alts"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "alts"))))
(DTypeSig false "desugarRecPat" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Pat"))))))
(DFunDef false "desugarRecPat" ((PVar "oracle") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EVar "oGetCtorFields") (EVar "oracle")) (EVar "name")) (arm (PCon "None") () (EVar "PWild")) (arm (PCon "Some" (PVar "fieldOrder")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "RecPatField" (PVar "f") PWild PWild (PVar "mPat"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "mPat")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "fields")))) (DoExpr (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "lookupRecField") (EVar "oracle")) (EVar "written"))) (EVar "fieldOrder"))))))))
(DTypeSig false "lookupRecField" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Pat"))) (TyFun (TyCon "String") (TyCon "Pat")))))
(DFunDef false "lookupRecField" ((PVar "oracle") (PVar "fields") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "fields")) (arm (PCon "None") () (EVar "PWild")) (arm (PCon "Some" (PCon "None")) () (EVar "PWild")) (arm (PCon "Some" (PCon "Some" (PVar "p"))) () (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p")))))
(DTypeSig false "specializeCon" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "specializeCon" ((PVar "c") (PVar "arity") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "row") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "specConRow") (EVar "c")) (EVar "arity")) (EVar "row")) (arm (PCon "Some" (PVar "r")) () (EBinOp "::" (EVar "r") (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "rows"))))
(DTypeSig false "specConRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "specConRow" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "specConRow" ((PVar "c") PWild (PCons (PCon "PCon" (PVar "c2") PWild (PVar "args")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "c2") (EVar "c")) (EApp (EVar "Some") (EBinOp "++" (EVar "args") (EVar "rest"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "specConRow" (PWild (PVar "arity") (PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) (PVar "rest"))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")) (EVar "rest"))))
(DFunDef false "specConRow" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "specializeLit" (TyFun (TyCon "Lit") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "specializeLit" (PWild (PList)) (EListLit))
(DFunDef false "specializeLit" ((PVar "l") (PCons (PVar "row") (PVar "rest"))) (EMatch (EApp (EApp (EVar "specLitRow") (EVar "l")) (EVar "row")) (arm (PCon "Some" (PVar "r")) () (EBinOp "::" (EVar "r") (EApp (EApp (EVar "specializeLit") (EVar "l")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "specializeLit") (EVar "l")) (EVar "rest")))))
(DTypeSig false "specLitRow" (TyFun (TyCon "Lit") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "specLitRow" (PWild (PList)) (EVar "None"))
(DFunDef false "specLitRow" ((PVar "l") (PCons (PCon "PLit" (PVar "l2")) (PVar "rest"))) (EIf (EApp (EApp (EVar "litEq") (EVar "l2")) (EVar "l")) (EApp (EVar "Some") (EVar "rest")) (EVar "None")))
(DFunDef false "specLitRow" (PWild (PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) (PVar "rest"))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "specLitRow" (PWild PWild) (EVar "None"))
(DTypeSig false "litEq" (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyCon "Bool"))))
(DFunDef false "litEq" ((PCon "LInt" (PVar "a")) (PCon "LInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LFloat" (PVar "a")) (PCon "LFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LString" (PVar "a")) (PCon "LString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LChar" (PVar "a")) (PCon "LChar" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LByte" (PVar "a")) (PCon "LByte" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LByte" (PVar "a")) (PCon "LInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LInt" (PVar "a")) (PCon "LByte" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LBool" (PVar "a")) (PCon "LBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LUnit") (PCon "LUnit")) (EVar "True"))
(DFunDef false "litEq" ((PCon "LU64" (PVar "ah") (PVar "al")) (PCon "LU64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "litEq" ((PCon "LI64" (PVar "ah") (PVar "al")) (PCon "LI64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "litEq" (PWild PWild) (EVar "False"))
(DTypeSig false "defaultMatrix" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "defaultMatrix" ((PList)) (EListLit))
(DFunDef false "defaultMatrix" ((PCons (PVar "row") (PVar "rest"))) (EMatch (EApp (EVar "defRow") (EVar "row")) (arm (PCon "Some" (PVar "r")) () (EBinOp "::" (EVar "r") (EApp (EVar "defaultMatrix") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "defaultMatrix") (EVar "rest")))))
(DTypeSig false "defRow" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "defRow" ((PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) (PVar "rest"))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "defRow" (PWild) (EVar "None"))
(DTypeSig false "headCtors" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "headCtors" ((PList)) (EListLit))
(DFunDef false "headCtors" ((PCons (PCons (PCon "PCon" (PVar "c") PWild PWild) PWild) (PVar "rest"))) (EBinOp "::" (EVar "c") (EApp (EVar "headCtors") (EVar "rest"))))
(DFunDef false "headCtors" ((PCons PWild (PVar "rest"))) (EApp (EVar "headCtors") (EVar "rest")))
(DTypeSig false "columnCtors" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "columnCtors" ((PVar "oracle") (PCon "Some" (PVar "t")) PWild) (EApp (EApp (EVar "oGetCtors") (EVar "oracle")) (EVar "t")))
(DFunDef false "columnCtors" ((PVar "oracle") (PCon "None") (PVar "pmat")) (EApp (EApp (EVar "siblingsOfHeads") (EVar "oracle")) (EApp (EVar "headCtors") (EVar "pmat"))))
(DTypeSig true "oGetCtorSiblings" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oGetCtorSiblings" ((PVar "oracle") (PVar "c")) (EMatch (EApp (EVar "tupleArityOfName") (EVar "c")) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EListLit (EVar "c")))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "ctorSiblings")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "siblingsOfHeads" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "siblingsOfHeads" (PWild (PList)) (EVar "None"))
(DFunDef false "siblingsOfHeads" ((PVar "oracle") (PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EVar "oGetCtorSiblings") (EVar "oracle")) (EVar "c")) (arm (PCon "Some" (PVar "names")) () (EApp (EVar "Some") (EVar "names"))) (arm (PCon "None") () (EApp (EApp (EVar "siblingsOfHeads") (EVar "oracle")) (EVar "cs")))))
(DTypeSig true "useful" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "useful" (PWild PWild (PList) PWild) (EVar "True"))
(DFunDef false "useful" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PVar "query")) (EMatch (EUnOp "!" (EFieldAccess (EVar "oracle") "search")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EVar "searchUseful") (EVar "s")) (EVar "pmat")) (EVar "query"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "stepsLeft")) (EApp (EVar "directSteps") (EVar "pmat")))) (DoLet false false (PVar "answer") (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "query"))) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 0))) (EVar "answer") (EApp (EApp (EApp (EVar "searchUseful") (EApp (EVar "startSearch") (EVar "oracle"))) (EVar "pmat")) (EVar "query"))))))))
(DTypeSig false "directSteps" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Int")))
(DFunDef false "directSteps" ((PVar "pmat")) (EBinOp "+" (ELit (LInt 10000)) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "listLen") (EVar "pmat")))))
(DTypeSig false "startSearch" (TyFun (TyCon "Oracle") (TyCon "Search")))
(DFunDef false "startSearch" ((PVar "oracle")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EApp (EVar "newSearch") (EApp (EVar "oGetArity") (EVar "oracle"))) (EApp (EVar "oGetCtorSiblings") (EVar "oracle"))) (EVar "searchBudget"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "search")) (EApp (EVar "Some") (EVar "s")))) (DoExpr (EVar "s"))))
(DTypeSig false "searchBudget" (TyCon "Int"))
(DFunDef false "searchBudget" () (ELit (LInt 20000000)))
(DTypeSig false "usefulIn" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulIn" (PWild PWild (PList) PWild) (EVar "True"))
(DFunDef false "usefulIn" (PWild PWild (PCons PWild PWild) (PList)) (EVar "False"))
(DFunDef false "usefulIn" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PCons (PVar "h") (PVar "restQ"))) (EIf (EBinOp "<=" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 0))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "stepsLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "usefulHead") (EVar "oracle")) (EVar "col0")) (EApp (EApp (EVar "expandOrHeads") (EVar "oracle")) (EVar "pmat"))) (EVar "h")) (EVar "restQ")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "expandOrHeads" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "expandOrHeads" ((PVar "oracle") (PVar "pmat")) (EIf (EBinOp "&&" (EFieldAccess (EVar "oracle") "scanOr") (EApp (EApp (EVar "anyList") (EVar "isOrHead")) (EVar "pmat"))) (EApp (EVar "expandOrRows") (EVar "pmat")) (EIf (EVar "otherwise") (EVar "pmat") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isOrHead" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isOrHead" ((PCons (PCon "POr" PWild) PWild)) (EVar "True"))
(DFunDef false "isOrHead" (PWild) (EVar "False"))
(DTypeSig false "expandOrRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "expandOrRows" ((PList)) (EListLit))
(DFunDef false "expandOrRows" ((PCons (PCons (PCon "POr" (PVar "alts")) (PVar "tl")) (PVar "rows"))) (EApp (EVar "expandOrRows") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "$sec$s") (EVar "tl")))) (EVar "alts")) (EVar "rows"))))
(DFunDef false "expandOrRows" ((PCons (PVar "row") (PVar "rows"))) (EBinOp "::" (EVar "row") (EApp (EVar "expandOrRows") (EVar "rows"))))
(DTypeSig false "usefulHead" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))))
(DFunDef false "usefulHead" ((PVar "oracle") PWild (PVar "pmat") (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EApp (EApp (EVar "specializeCon") (EVar "c")) (EApp (EVar "listLen") (EVar "args"))) (EVar "pmat"))) (EBinOp "++" (EVar "args") (EVar "restQ"))))
(DFunDef false "usefulHead" ((PVar "oracle") PWild (PVar "pmat") (PCon "PLit" (PVar "l")) (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EApp (EVar "specializeLit") (EVar "l")) (EVar "pmat"))) (EVar "restQ")))
(DFunDef false "usefulHead" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PCon "POr" (PVar "alts")) (PVar "restQ")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EBinOp "::" (EVar "a") (EVar "restQ"))))) (EVar "alts")))
(DFunDef false "usefulHead" ((PVar "oracle") (PVar "col0") (PVar "pmat") PWild (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulWild") (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "restQ")))
(DTypeSig false "usefulWild" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulWild" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulWildCtors") (EVar "oracle")) (EApp (EApp (EApp (EVar "columnCtors") (EVar "oracle")) (EVar "col0")) (EVar "pmat"))) (EVar "pmat")) (EVar "restQ")))
(DTypeSig false "usefulWildCtors" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulWildCtors" ((PVar "oracle") (PCon "None") (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EVar "restQ")))
(DFunDef false "usefulWildCtors" ((PVar "oracle") (PCon "Some" (PVar "ctors")) (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulCovered") (EVar "oracle")) (EVar "ctors")) (EVar "pmat")) (EVar "restQ")))
(DTypeSig false "usefulCovered" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulCovered" ((PVar "oracle") (PVar "ctors") (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EApp (EVar "usefulBuckets") (EVar "oracle")) (EVar "ctors")) (EVar "pmat")) (EVar "restQ")) (EApp (EApp (EVar "headBuckets") (EVar "pmat")) (EVar "omEmpty"))))
(DTypeSig false "usefulBuckets" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyCon "Bool")))))))
(DFunDef false "usefulBuckets" ((PVar "oracle") (PVar "ctors") (PVar "pmat") (PVar "restQ") (PVar "buckets")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allCovered") (EVar "ctors")) (EVar "buckets"))) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EVar "restQ")) (EIf (EApp (EVar "anyWildHead") (EVar "pmat")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "usefulBranch") (EVar "oracle")) (EVar "pmat")) (EVar "restQ"))) (EVar "ctors")) (EIf (EVar "otherwise") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "usefulBranchIn") (EVar "oracle")) (EVar "buckets")) (EVar "restQ"))) (EVar "ctors")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "headBuckets" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "headBuckets" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "headBuckets" ((PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "headBuckets") (EVar "rest")) (EApp (EApp (EVar "headBucketRow") (EVar "row")) (EVar "acc"))))
(DTypeSig false "headBucketRow" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "headBucketRow" ((PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "tl")) (PVar "acc")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EBinOp "::" (EBinOp "++" (EVar "args") (EVar "tl")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "acc"))))) (EVar "acc")))
(DFunDef false "headBucketRow" (PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "anyWildHead" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Bool")))
(DFunDef false "anyWildHead" ((PList)) (EVar "False"))
(DFunDef false "anyWildHead" ((PCons (PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) PWild) PWild)) (EVar "True"))
(DFunDef false "anyWildHead" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyWildHead") (EVar "rest")))
(DTypeSig false "allCovered" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyCon "Bool"))))
(DFunDef false "allCovered" ((PVar "ctors") (PVar "buckets")) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "buckets")))) (EVar "ctors")))
(DTypeSig false "usefulBranch" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "usefulBranch" ((PVar "oracle") (PVar "pmat") (PVar "restQ") (PVar "c")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EApp (EApp (EVar "specializeCon") (EVar "c")) (EVar "a")) (EVar "pmat"))) (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "a")) (EVar "PWild")) (EVar "restQ"))))))
(DTypeSig false "usefulBranchIn" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "usefulBranchIn" ((PVar "oracle") (PVar "buckets") (PVar "restQ") (PVar "c")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (DoLet false false (PVar "rows") (EApp (EVar "reverseL") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "buckets"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EVar "rows")) (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "a")) (EVar "PWild")) (EVar "restQ"))))))
(DTypeSig true "patUnreachable" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Pat") (TyCon "Bool"))))))
(DFunDef false "patUnreachable" (PWild PWild PWild (PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patUnreachable" ((PVar "oracle") (PVar "col0") (PVar "precMatrix") (PVar "qpat")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EVar "col0")) (EVar "precMatrix")) (EListLit (EVar "qpat")))))
(DData Public "HeadRows" () ((variant "HeadRows" (ConNamed (field "hrKeys" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows")))) (field "hrUnkeyed" (TyCon "Bool"))))) ())
(DTypeSig true "noHeadRows" (TyCon "HeadRows"))
(DFunDef false "noHeadRows" () (ERecordCreate "HeadRows" ((fa "hrKeys" (EVar "omEmpty")) (fa "hrUnkeyed" (EVar "False")))))
(DTypeSig true "noteHeads" (TyFun (TyCon "Pat") (TyFun (TyCon "HeadRows") (TyCon "HeadRows"))))
(DFunDef false "noteHeads" ((PCon "POr" (PVar "alts")) (PVar "heads")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "h") (PVar "a")) (EApp (EApp (EVar "noteHeads") (EVar "a")) (EVar "h")))) (EVar "heads")) (EVar "alts")))
(DFunDef false "noteHeads" ((PVar "p") (PVar "heads")) (EMatch (EApp (EVar "headKey") (EVar "p")) (arm (PCon "None") () (ERecordUpdate (EVar "heads") ((fa "hrUnkeyed" (EVar "True"))))) (arm (PCon "Some" (PVar "key")) () (EBlock (DoLet false false (PVar "args") (EApp (EVar "ctorArgs") (EVar "p"))) (DoLet false false (PVar "below") (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "heads") "hrKeys")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "noHeadRows"))) (EVar "args"))))) (DoExpr (ERecordUpdate (EVar "heads") ((fa "hrKeys" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EVar "noteArgs") (EVar "args")) (EVar "below"))) (EFieldAccess (EVar "heads") "hrKeys"))))))))))
(DTypeSig false "noteArgs" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "HeadRows")) (TyApp (TyCon "List") (TyCon "HeadRows")))))
(DFunDef false "noteArgs" (PWild (PList)) (EListLit))
(DFunDef false "noteArgs" ((PList) (PVar "below")) (EApp (EApp (EVar "map") (ELam ((PVar "h")) (ERecordUpdate (EVar "h") ((fa "hrUnkeyed" (EVar "True")))))) (EVar "below")))
(DFunDef false "noteArgs" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "h") (PVar "hs"))) (EBinOp "::" (EApp (EApp (EVar "noteHeads") (EVar "p")) (EVar "h")) (EApp (EApp (EVar "noteArgs") (EVar "ps")) (EVar "hs"))))
(DTypeSig false "ctorArgs" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "ctorArgs" ((PCon "PCon" PWild PWild (PVar "args"))) (EVar "args"))
(DFunDef false "ctorArgs" (PWild) (EListLit))
(DTypeSig true "escapesHeads" (TyFun (TyCon "HeadRows") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "escapesHeads" ((PVar "heads") (PVar "p")) (EIf (EFieldAccess (EVar "heads") "hrUnkeyed") (EVar "False") (EIf (EVar "otherwise") (EMatch (EVar "p") (arm (PCon "POr" (PVar "alts")) () (EApp (EApp (EVar "anyList") (EApp (EVar "escapesHeads") (EVar "heads"))) (EVar "alts"))) (arm PWild () (EMatch (EApp (EVar "headKey") (EVar "p")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "key")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "heads") "hrKeys")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "below")) () (EApp (EApp (EVar "anyEscapes") (EVar "below")) (EApp (EVar "ctorArgs") (EVar "p"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "anyEscapes" (TyFun (TyApp (TyCon "List") (TyCon "HeadRows")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))
(DFunDef false "anyEscapes" ((PCons (PVar "h") (PVar "hs")) (PCons (PVar "p") (PVar "ps"))) (EBinOp "||" (EApp (EApp (EVar "escapesHeads") (EVar "h")) (EVar "p")) (EApp (EApp (EVar "anyEscapes") (EVar "hs")) (EVar "ps"))))
(DFunDef false "anyEscapes" (PWild PWild) (EVar "False"))
(DTypeSig true "headKey" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headKey" ((PCon "PCon" (PVar "c") PWild PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "con ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (POr (PCon "LInt" (PVar "n")) (PCon "LByte" (PVar "n"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "int ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (PCon "LChar" (PVar "c")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "char ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "string ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (POr (PCon "LFloat" PWild) (PCon "LBool" PWild) (PCon "LUnit") (PCon "LU64" PWild PWild) (PCon "LI64" PWild PWild)))) (EVar "None"))
(DFunDef false "headKey" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "PAs" PWild PWild PWild PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "POr" PWild) (PCon "PLoc" PWild PWild))) (EVar "None"))
(DData Public "DeadAlt" () ((variant "DeadAlt" (ConPos (TyCon "Bool") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "DeadAlt")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeadAlt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DeadAlt" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "DeadAlt")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeadAlt" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DeadAlt ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "unreachableAlts" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "DeadAlt") (TyApp (TyCon "Option") (TyCon "Loc"))))))))))
(DFunDef false "unreachableAlts" ((PVar "oracle") (PVar "col0") (PVar "precMatrix") (PVar "unguarded") (PVar "pat")) (ELetGroup ((lgb "deadIn" (clause ((PVar "nested") (PVar "place") (PVar "covered") (PCon "POr" (PVar "alts"))) (EApp (EApp (EApp (EApp (EApp (EVar "deadFrom") (EVar "nested")) (EVar "place")) (ELit (LInt 1))) (EVar "covered")) (EVar "alts"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "deadAmong") (EBinOp ">>" (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "place"))) (EVar "covered")) (EVar "args"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PTuple" (PVar "args"))) (EApp (EApp (EApp (EVar "deadAmong") (EBinOp ">>" (EVar "PTuple") (EVar "place"))) (EVar "covered")) (EVar "args"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PList" (PVar "args"))) (EApp (EApp (EApp (EVar "deadAmong") (EBinOp ">>" (EVar "PList") (EVar "place"))) (EVar "covered")) (EVar "args"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (ELam ((PVar "q")) (EApp (EVar "place") (EApp (EApp (EVar "PCons") (EVar "q")) (EVar "t"))))) (EVar "covered")) (EVar "h")) (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (ELam ((PVar "q")) (EApp (EVar "place") (EApp (EApp (EVar "PCons") (EVar "h")) (EVar "q"))))) (EVar "covered")) (EVar "t")))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "rest"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub")))) (EMatch (EVar "sub") (arm (PCon "Some" (PVar "p")) () (EBlock (DoLet false true (PVar "within") (ELam ((PVar "q")) (EBlock (DoLet false false (PVar "field") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "q")))) (DoExpr (EApp (EVar "place") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EApp (EVar "updateAt") (EVar "i")) (EVar "field")) (EVar "fields"))) (EVar "rest"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (EVar "within")) (EVar "covered")) (EVar "p"))))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "indexed") (EVar "fields")))) (clause ((PVar "nested") (PVar "place") (PVar "covered") (POr (PCon "PLoc" PWild (PVar "p")) (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild))) (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "nested")) (EVar "place")) (EVar "covered")) (EVar "p"))) (clause (PWild PWild PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))) (lgb "deadAmong" (clause ((PVar "place") (PVar "covered") (PVar "args")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "arg"))) (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (ELam ((PVar "q")) (EApp (EVar "place") (EApp (EApp (EApp (EVar "updateAt") (EVar "i")) (EVar "q")) (EVar "args"))))) (EVar "covered")) (EVar "arg")))) (EApp (EVar "indexed") (EVar "args"))))) (lgb "deadFrom" (clause (PWild PWild PWild PWild (PList)) (EListLit)) (clause ((PVar "nested") (PVar "place") (PVar "k") (PVar "covered") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "q") (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "place") (EVar "a")))) (DoLet false false (PVar "covered2") (EIf (EVar "unguarded") (EBinOp "::" (EListLit (EVar "q")) (EVar "covered")) (EVar "covered"))) (DoLet false false (PVar "later") (EApp (EApp (EApp (EApp (EApp (EVar "deadFrom") (EVar "nested")) (EVar "place")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "covered2")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "patUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "covered")) (EVar "q")) (EBinOp "::" (ETuple (EApp (EApp (EVar "DeadAlt") (EVar "nested")) (EVar "k")) (EApp (EVar "patLoc") (EVar "a"))) (EVar "later")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (EVar "place")) (EVar "covered")) (EVar "a")) (EVar "later")))))))) (EIf (EFieldAccess (EVar "oracle") "scanOr") (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "False")) (EVar "identity")) (EVar "precMatrix")) (EVar "pat")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "patHasRange" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patHasRange" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patHasRange" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "args")))
(DFunDef false "patHasRange" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EVar "patHasRange") (EVar "h")) (EApp (EVar "patHasRange") (EVar "t"))))
(DFunDef false "patHasRange" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "ps")))
(DFunDef false "patHasRange" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "ps")))
(DFunDef false "patHasRange" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patHasRange") (EVar "p")))
(DFunDef false "patHasRange" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "ps")))
(DFunDef false "patHasRange" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "anyList") (EVar "recFieldHasRange")) (EVar "fields")))
(DFunDef false "patHasRange" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patHasRange") (EVar "p")))
(DFunDef false "patHasRange" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild))) (EVar "False"))
(DTypeSig false "recFieldHasRange" (TyFun (TyCon "RecPatField") (TyCon "Bool")))
(DFunDef false "recFieldHasRange" ((PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EVar "False"))
(DFunDef false "recFieldHasRange" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patHasRange") (EVar "p")))
(DTypeSig true "usefulWitness" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))))
(DFunDef false "usefulWitness" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PVar "ncols")) (EMatch (EUnOp "!" (EFieldAccess (EVar "oracle") "search")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EApp (EVar "searchedBranches") (EVar "s"))) (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "ncols"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "stepsLeft")) (EApp (EVar "directSteps") (EVar "pmat")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EApp (EVar "countedBranches") (EFieldAccess (EVar "oracle") "stepsLeft"))) (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "ncols"))) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 0))) (EVar "found") (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EApp (EVar "searchedBranches") (EApp (EVar "startSearch") (EVar "oracle")))) (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "ncols"))))))))
(DTypeAlias false "Enters" () (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DTypeSig false "countedBranches" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Enters")))
(DFunDef false "countedBranches" ((PVar "steps")) (ELam (PWild PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "steps")) (EBinOp "-" (EUnOp "!" (EVar "steps")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EUnOp "!" (EVar "steps")) (ELit (LInt 0)))))))
(DTypeSig false "searchedBranches" (TyFun (TyCon "Search") (TyCon "Enters")))
(DFunDef false "searchedBranches" ((PVar "s")) (ELam ((PVar "rows") (PVar "ncols")) (EBinOp "&&" (EApp (EApp (EApp (EVar "searchUseful") (EVar "s")) (EVar "rows")) (EApp (EApp (EVar "replicate") (EVar "ncols")) (EVar "PWild"))) (EApp (EVar "not") (EApp (EVar "searchSpent") (EVar "s"))))))
(DTypeSig false "witnessIn" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessIn" (PWild PWild PWild (PList) (PVar "ncols")) (EApp (EVar "Some") (EApp (EApp (EVar "replicate") (EVar "ncols")) (EVar "PWild"))))
(DFunDef false "witnessIn" (PWild PWild PWild (PCons PWild PWild) (PLit (LInt 0))) (EVar "None"))
(DFunDef false "witnessIn" ((PVar "enters") (PVar "oracle") (PVar "col0") (PVar "pmat0") (PVar "ncols")) (EBlock (DoLet false false (PVar "pmat") (EApp (EApp (EVar "expandOrHeads") (EVar "oracle")) (EVar "pmat0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "witnessWild") (EVar "enters")) (EVar "oracle")) (EApp (EApp (EApp (EVar "columnCtors") (EVar "oracle")) (EVar "col0")) (EVar "pmat"))) (EVar "pmat")) (EVar "ncols")))))
(DTypeSig false "witnessWild" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessWild" ((PVar "enters") (PVar "oracle") (PCon "None") (PVar "pmat") (PVar "ncols")) (EApp (EApp (EVar "witnessPrepend") (EVar "PWild")) (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EVar "enters")) (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EBinOp "-" (EVar "ncols") (ELit (LInt 1))))))
(DFunDef false "witnessWild" ((PVar "enters") (PVar "oracle") (PCon "Some" (PVar "ctors")) (PVar "pmat") (PVar "ncols")) (EApp (EApp (EApp (EApp (EApp (EVar "witnessSig") (EVar "enters")) (EVar "oracle")) (EVar "ctors")) (EVar "pmat")) (EVar "ncols")))
(DTypeSig false "witnessSig" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessSig" ((PVar "enters") (PVar "oracle") (PVar "ctors") (PVar "pmat") (PVar "ncols")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EVar "headBuckets") (EVar "pmat")) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EApp (EVar "allCovered") (EVar "ctors")) (EVar "buckets")) (EBlock (DoLet false false (PVar "branchRows") (EIf (EApp (EVar "anyWildHead") (EVar "pmat")) (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "specializeCon") (EVar "c")) (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (EVar "pmat"))) (ELam ((PVar "c")) (EApp (EVar "reverseL") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "buckets"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "firstWitnessBranch") (EVar "enters")) (EVar "oracle")) (EVar "ctors")) (EVar "branchRows")) (EVar "ncols")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EVar "missingCtorPat") (EVar "oracle")) (EVar "ctors")) (EVar "buckets")) (EVar "$sec$s")))) (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EVar "enters")) (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EBinOp "-" (EVar "ncols") (ELit (LInt 1)))))))))
(DTypeSig false "firstWitnessBranch" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "firstWitnessBranch" ((PVar "enters") (PVar "oracle") (PVar "xs0") (PVar "branchRows") (PVar "ncols")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "witnessBranch") (EVar "enters")) (EVar "oracle")) (EVar "c")) (EApp (EVar "branchRows") (EVar "c"))) (EVar "ncols")) (arm (PCon "Some" (PVar "w")) () (EApp (EVar "Some") (EVar "w"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "cs"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "witnessBranch" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessBranch" ((PVar "enters") (PVar "oracle") (PVar "c") (PVar "rows") (PVar "ncols")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (DoLet false false (PVar "width") (EBinOp "-" (EBinOp "+" (EVar "a") (EVar "ncols")) (ELit (LInt 1)))) (DoExpr (EIf (EApp (EApp (EVar "enters") (EVar "rows")) (EVar "width")) (EApp (EApp (EVar "map") (ELam ((PVar "ws")) (EBinOp "::" (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "take") (EVar "a")) (EVar "ws"))) (EApp (EApp (EVar "drop") (EVar "a")) (EVar "ws"))))) (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EVar "enters")) (EVar "oracle")) (EVar "None")) (EVar "rows")) (EVar "width"))) (EVar "None")))))
(DTypeSig false "witnessPrepend" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "witnessPrepend" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "witnessPrepend" ((PVar "p") (PCon "Some" (PVar "ws"))) (EApp (EVar "Some") (EBinOp "::" (EVar "p") (EVar "ws"))))
(DTypeSig false "missingCtorPat" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyCon "Pat")))))
(DFunDef false "missingCtorPat" ((PVar "oracle") (PVar "ctors") (PVar "present")) (EMatch (EApp (EApp (EVar "firstMissing") (EVar "ctors")) (EVar "present")) (arm (PCon "None") () (EVar "PWild")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "replicate") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (EVar "PWild"))))))
(DTypeSig false "firstMissing" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstMissing" ((PList) PWild) (EVar "None"))
(DFunDef false "firstMissing" ((PCons (PVar "c") (PVar "cs")) (PVar "present")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "present")) (EApp (EApp (EVar "firstMissing") (EVar "cs")) (EVar "present")) (EApp (EVar "Some") (EVar "c"))))
(DTypeSig true "renderWitness" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "renderWitness" ((PVar "p")) (EApp (EApp (EVar "renderWit") (EVar "False")) (EVar "p")))
(DTypeSig false "renderWit" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyCon "String"))))
(DFunDef false "renderWit" ((PVar "paren") (PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EApp (EApp (EVar "renderConWit") (EVar "paren")) (EVar "c")) (EVar "args")))
(DFunDef false "renderWit" (PWild PWild) (ELit (LString "_")))
(DTypeSig false "renderConWit" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "String")))))
(DFunDef false "renderConWit" ((PVar "paren") (PVar "c") (PVar "args")) (EIf (EBinOp "==" (EVar "c") (EVar "listNilCtor")) (ELit (LString "[]")) (EIf (EBinOp "==" (EVar "c") (EVar "listConsCtor")) (EApp (EApp (EVar "renderCons") (EVar "paren")) (EVar "args")) (EIf (EBinOp "==" (EVar "c") (EVar "unitCtor")) (ELit (LString "()")) (EMatch (EApp (EVar "tupleArityOfName") (EVar "c")) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "renderWit") (EVar "False"))) (EVar "args"))))) (ELit (LString ")")))) (arm (PVar "$guard$miss") () (EIf (EApp (EVar "isEmptyArgs") (EVar "args")) (EApp (EVar "identityName") (EVar "c")) (EIf (EVar "otherwise") (EApp (EApp (EVar "parenWrapWit") (EVar "paren")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "identityName") (EVar "c")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "renderWit") (EVar "True"))) (EVar "args"))))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "renderCons" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "String"))))
(DFunDef false "renderCons" ((PVar "paren") (PCons (PVar "h") (PCons (PVar "t") PWild))) (EApp (EApp (EVar "parenWrapWit") (EVar "paren")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderWit") (EVar "True")) (EVar "h")))) (ELit (LString " :: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderWit") (EVar "False")) (EVar "t")))) (ELit (LString "")))))
(DFunDef false "renderCons" (PWild PWild) (ELit (LString "_ :: _")))
(DTypeSig false "isEmptyArgs" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isEmptyArgs" ((PList)) (EVar "True"))
(DFunDef false "isEmptyArgs" ((PCons PWild PWild)) (EVar "False"))
(DTypeSig false "parenWrapWit" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "parenWrapWit" ((PCon "True") (PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))))
(DFunDef false "parenWrapWit" ((PCon "False") (PVar "s")) (EVar "s"))
(DTypeSig false "isIrrefutablePat" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isIrrefutablePat" ((PVar "oracle") (PVar "p")) (EBinOp "||" (EApp (EVar "plainParameter") (EVar "p")) (EBinOp "&&" (EApp (EApp (EVar "recFieldsKnown") (EVar "oracle")) (EVar "p")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EVar "None")) (EListLit (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p"))))) (EListLit (EVar "PWild")))))))
(DTypeSig false "boolAlwaysTrue" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "boolAlwaysTrue" ((PVar "bound") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "boolAlwaysTrue") (EVar "bound")) (EVar "e")))
(DFunDef false "boolAlwaysTrue" ((PVar "bound") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "boolAlwaysTrue") (EVar "bound")) (EVar "e")))
(DFunDef false "boolAlwaysTrue" ((PVar "bound") (PCon "EVar" (PLit (LString "otherwise")))) (EApp (EVar "not") (EApp (EVar "bound") (ELit LUnit))))
(DFunDef false "boolAlwaysTrue" (PWild (PCon "EVar" (PLit (LString "True")))) (EVar "True"))
(DFunDef false "boolAlwaysTrue" (PWild (PCon "ELit" (PCon "LBool" (PCon "True")))) (EVar "True"))
(DFunDef false "boolAlwaysTrue" (PWild PWild) (EVar "False"))
(DTypeSig false "guardAlwaysFires" (TyFun (TyCon "Oracle") (TyFun (TyCon "Guard") (TyCon "Bool"))))
(DFunDef false "guardAlwaysFires" ((PVar "oracle") (PCon "GBool" (PVar "e"))) (EApp (EApp (EVar "boolAlwaysTrue") (EFieldAccess (EVar "oracle") "otherwiseBound")) (EVar "e")))
(DFunDef false "guardAlwaysFires" ((PVar "oracle") (PCon "GBind" (PVar "p") PWild)) (EApp (EApp (EVar "isIrrefutablePat") (EVar "oracle")) (EVar "p")))
(DTypeSig false "guardsDecidablyExhaustive" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool"))))
(DFunDef false "guardsDecidablyExhaustive" ((PVar "oracle") (PVar "gs")) (EApp (EApp (EVar "allList") (EApp (EVar "guardAlwaysFires") (EVar "oracle"))) (EVar "gs")))
(DTypeSig false "guardArmsTotal" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Bool"))))
(DFunDef false "guardArmsTotal" ((PVar "oracle") (PVar "arms")) (EApp (EApp (EVar "anyList") (EApp (EVar "guardArmTotal") (EVar "oracle"))) (EVar "arms")))
(DTypeSig false "guardArmTotal" (TyFun (TyCon "Oracle") (TyFun (TyCon "GuardArm") (TyCon "Bool"))))
(DFunDef false "guardArmTotal" ((PVar "oracle") (PCon "GuardArm" (PVar "gs") PWild)) (EApp (EApp (EVar "guardsDecidablyExhaustive") (EVar "oracle")) (EVar "gs")))
(DTypeSig false "clauseGuardsTotal" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "clauseGuardsTotal" ((PVar "oracle") (PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "clauseIsGuardedPartial") (EVar "oracle")) (EVar "c"))))
(DTypeSig false "clauseIsGuardedPartial" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "clauseIsGuardedPartial" ((PVar "oracle") (PTuple PWild (PVar "body"))) (EMatch (EApp (EVar "underWhere") (EVar "body")) (arm (PCon "EGuards" (PVar "arms")) () (EApp (EVar "not") (EApp (EApp (EVar "guardArmsTotal") (EVar "oracle")) (EVar "arms")))) (arm PWild () (EVar "False"))))
(DTypeSig false "underWhere" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "underWhere" ((PCon "ELetGroup" PWild (PVar "body"))) (EApp (EVar "underWhere") (EVar "body")))
(DFunDef false "underWhere" ((PVar "body")) (EVar "body"))
(DTypeSig false "clausePats" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "clausePats" ((PTuple (PVar "pats") PWild)) (EVar "pats"))
(DTypeSig false "guardWarning" (TyCon "String"))
(DFunDef false "guardWarning" () (ELit (LString "Warning: guards may not be exhaustive")))
(DTypeSig false "plainCatchAll" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "plainCatchAll" ((PTuple (PVar "pats") (PVar "body"))) (EMatch (EApp (EVar "underWhere") (EVar "body")) (arm (PCon "EGuards" PWild) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "allList") (EVar "plainParameter")) (EVar "pats")))))
(DTypeSig false "plainParameter" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "plainParameter" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "plainParameter" ((PCon "PWild")) (EVar "True"))
(DFunDef false "plainParameter" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "plainParameter") (EVar "p")))
(DFunDef false "plainParameter" (PWild) (EVar "False"))
(DTypeSig false "checkGroup" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkGroup" (PWild PWild (PList (PVar "clause"))) (EIf (EApp (EVar "plainCatchAll") (EVar "clause")) (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkGroup" ((PVar "oracle0") (PVar "name") (PVar "clauses")) (ELetGroup ((lgb "oracle" (clause () (ERecordUpdate (EVar "oracle0") ((fa "search" (EApp (EVar "Ref") (EVar "None")))))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "clausePats") (EVar "c"))) (EApp (EVar "groupArity") (EVar "clauses"))))) (EVar "clauses")) (EListLit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EApp (EVar "clausePats") (EVar "c"))))) (EVar "clauses")) (EListLit) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EApp (EVar "checkGroupCoverage") (EVar "oracle")) (EVar "name")) (EVar "clauses")) (EApp (EApp (EApp (EVar "unreachableClauses") (EVar "oracle")) (EVar "name")) (EVar "clauses"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "checkGroupCoverage" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkGroupCoverage" ((PVar "oracle") (PVar "name") (PVar "clauses")) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "clauseIsGuardedPartial") (EVar "oracle"))) (EVar "clauses")) (EApp (EApp (EVar "checkGroupCovered") (EVar "oracle")) (EVar "clauses")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "checkGroupClauses") (EVar "oracle")) (EVar "name")) (EVar "clauses")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unreachableClauses" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "unreachableClauses" ((PVar "oracle") (PVar "name") (PVar "clauses")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "prec") (PVar "cols") (PCons (PAs "c" (PTuple (PVar "pats") (PVar "body"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "row") (EApp (EApp (EVar "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "pats"))) (DoLet false false (PVar "covers") (EBinOp "&&" (EApp (EApp (EVar "clauseGuardsTotal") (EVar "oracle")) (EVar "c")) (EApp (EApp (EVar "allList") (EApp (EVar "coversWhatItMatches") (EVar "oracle"))) (EVar "pats")))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "anyEscapes") (EVar "cols")) (EVar "row")) (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EVar "None")) (EVar "prec")) (EVar "row")))) (EBinOp "::" (ETuple (EVar "WUnreachableClause") (EApp (EVar "unreachableClauseMsg") (EVar "name")) (EApp (EVar "clauseLoc") (ETuple (EVar "pats") (EVar "body")))) (EApp (EApp (EApp (EVar "go") (EVar "prec")) (EVar "cols")) (EVar "rest"))) (EIf (EVar "covers") (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "row") (EVar "prec"))) (EApp (EApp (EApp (EVar "zipWith") (EVar "noteHeads")) (EVar "row")) (EVar "cols"))) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "prec")) (EVar "cols")) (EVar "rest"))))))))) (EIf (EBinOp "==" (EApp (EVar "groupArity") (EVar "clauses")) (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EListLit)) (EApp (EApp (EVar "replicate") (EApp (EVar "groupArity") (EVar "clauses"))) (EVar "noHeadRows"))) (EVar "clauses")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "unreachableClauseMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unreachableClauseMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: unreachable clause of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; earlier clauses already cover it"))))
(DTypeSig false "coversWhatItMatches" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "coversWhatItMatches" ((PVar "oracle") (PVar "p")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "p"))) (EApp (EApp (EVar "recFieldsKnown") (EVar "oracle")) (EVar "p"))))
(DTypeSig false "recFieldsKnown" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "recFieldsKnown" ((PVar "oracle") (PVar "p")) (EApp (EApp (EVar "allList") (EApp (EVar "knownFields") (EVar "oracle"))) (EApp (EVar "patRecCtors") (EVar "p"))))
(DTypeSig false "knownFields" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyCon "TyConOrigin") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "knownFields" ((PVar "oracle") (PTuple (PVar "org") (PVar "c"))) (EApp (EVar "isSome") (EApp (EApp (EVar "oGetCtorFields") (EVar "oracle")) (EApp (EApp (EApp (EVar "patCtorKey") (EVar "oracle")) (EVar "org")) (EVar "c")))))
(DTypeSig false "patRecCtors" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "TyConOrigin") (TyCon "String")))))
(DFunDef false "patRecCtors" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") PWild)) (EBinOp "::" (ETuple (EVar "org") (EVar "c")) (EApp (EApp (EVar "flatMap") (EVar "recFieldCtors")) (EVar "fields"))))
(DFunDef false "patRecCtors" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EVar "patRecCtors") (EVar "h")) (EApp (EVar "patRecCtors") (EVar "t"))))
(DFunDef false "patRecCtors" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patRecCtors") (EVar "p")))
(DFunDef false "patRecCtors" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patRecCtors") (EVar "p")))
(DFunDef false "patRecCtors" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))
(DTypeSig false "recFieldCtors" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "TyConOrigin") (TyCon "String")))))
(DFunDef false "recFieldCtors" ((PCon "RecPatField" PWild PWild PWild (PVar "mPat"))) (EMatch (EVar "mPat") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "patRecCtors") (EVar "p"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "checkGroupCovered" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "checkGroupCovered" ((PVar "oracle") (PVar "clauses")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "groupArity") (EVar "clauses"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "clauses"))) (DoLet false false (PVar "query") (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PTuple") (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (EApp (EVar "tupleCtorName") (EVar "arity"))))) (EVar "rows")) (EVar "query")) (EListLit (ETuple (EVar "WGuardInexhaustive") (EVar "guardWarning") (EApp (EVar "groupLoc") (EVar "clauses")))) (EListLit)))))
(DTypeSig false "checkGroupClauses" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkGroupClauses" ((PVar "oracle") (PVar "name") (PVar "clauses")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "groupArity") (EVar "clauses"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "clauses"))) (DoLet false false (PVar "query") (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PTuple") (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (EApp (EVar "tupleCtorName") (EVar "arity"))))) (EVar "rows")) (EVar "query")) (EListLit (ETuple (EVar "WNonexhaustiveClauses") (EApp (EApp (EApp (EApp (EVar "nonExhaustiveClausesMsg") (EVar "oracle")) (EVar "name")) (EVar "arity")) (EVar "rows")) (EApp (EVar "groupLoc") (EVar "clauses")))) (EListLit)))))
(DTypeSig false "nonExhaustiveClausesMsg" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "String"))))))
(DFunDef false "nonExhaustiveClausesMsg" ((PVar "oracle") (PVar "name") (PVar "arity") (PVar "rows")) (EMatch (EApp (EApp (EApp (EApp (EVar "usefulWitness") (EVar "oracle")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (EApp (EVar "tupleCtorName") (EVar "arity"))))) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PCons (PVar "w") PWild)) () (EBlock (DoLet false false (PVar "spelled") (EApp (EApp (EVar "respelledWitness") (EVar "oracle")) (EVar "w"))) (DoLet false false (PVar "witnessStr") (EApp (EApp (EVar "renderClauseWitness") (EVar "arity")) (EVar "spelled"))) (DoLet false false (PVar "hint") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add a `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderClauseParams") (EVar "spelled")))) (ELit (LString " = ...` clause")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: non-exhaustive clauses of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: missing `"))) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString "`; "))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: the clauses of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` overlap in too many ways to check that they cover every value; add a clause that takes any argument"))))))
(DTypeSig true "respelledWitness" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "respelledWitness" ((PVar "oracle") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EFieldAccess (EVar "oracle") "keySpelling") (EVar "c"))) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "respelledWitness") (EVar "oracle"))) (EVar "args"))))
(DFunDef false "respelledWitness" (PWild (PVar "p")) (EVar "p"))
(DTypeSig false "renderClauseWitness" (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyCon "String"))))
(DFunDef false "renderClauseWitness" ((PLit (LInt 1)) (PCon "PCon" PWild PWild (PCons (PVar "inner") PWild))) (EApp (EVar "renderWitness") (EVar "inner")))
(DFunDef false "renderClauseWitness" (PWild (PVar "w")) (EApp (EVar "renderWitness") (EVar "w")))
(DTypeSig false "renderClauseParams" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "renderClauseParams" ((PVar "w")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "renderWit") (EVar "True"))) (EApp (EVar "ctorArgs") (EVar "w")))))
(DTypeSig false "groupLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "groupLoc" ((PList)) (EVar "None"))
(DFunDef false "groupLoc" ((PCons (PTuple PWild (PVar "body")) PWild)) (EApp (EVar "clauseBodyLoc") (EVar "body")))
(DTypeSig false "clauseBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "clauseBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "clauseBodyLoc" ((PCon "EDoOrigin" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "clauseBodyLoc" ((PCon "EGuards" (PVar "arms"))) (EApp (EVar "guardArmsLoc") (EVar "arms")))
(DFunDef false "clauseBodyLoc" (PWild) (EVar "None"))
(DTypeSig false "leftmostLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "leftmostLoc" ((PCon "EBinOp" PWild (PVar "l") PWild PWild)) (EApp (EVar "leftmostLoc") (EVar "l")))
(DFunDef false "leftmostLoc" ((PCon "EInfix" PWild (PVar "l") PWild)) (EApp (EVar "leftmostLoc") (EVar "l")))
(DFunDef false "leftmostLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "leftmostLoc") (EVar "f")))
(DFunDef false "leftmostLoc" ((PVar "e")) (EApp (EVar "clauseBodyLoc") (EVar "e")))
(DTypeSig false "guardArmsLoc" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "guardArmsLoc" ((PList)) (EVar "None"))
(DFunDef false "guardArmsLoc" ((PCons (PCon "GuardArm" (PVar "guards") (PVar "body")) (PVar "rest"))) (EMatch (EApp (EVar "clauseBodyLoc") (EVar "body")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EMatch (EApp (EVar "guardCondsLoc") (EVar "guards")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "guardArmsLoc") (EVar "rest")))))))
(DTypeSig false "guardCondsLoc" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "guardCondsLoc" ((PList)) (EVar "None"))
(DFunDef false "guardCondsLoc" ((PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EMatch (EApp (EVar "clauseBodyLoc") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "guardCondsLoc") (EVar "rest")))))
(DFunDef false "guardCondsLoc" ((PCons (PCon "GBind" PWild (PVar "e")) (PVar "rest"))) (EMatch (EApp (EVar "clauseBodyLoc") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "guardCondsLoc") (EVar "rest")))))
(DTypeSig false "holdsRejectedCtor" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "||" (EApp (EFieldAccess (EVar "oracle") "rejectedCtor") (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild)) (EBinOp "||" (EApp (EFieldAccess (EVar "oracle") "rejectedCtor") (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "recFieldHoldsRejected") (EVar "oracle"))) (EVar "fields"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "h")) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "t"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "p")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "p")))
(DFunDef false "holdsRejectedCtor" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig false "recFieldHoldsRejected" (TyFun (TyCon "Oracle") (TyFun (TyCon "RecPatField") (TyCon "Bool"))))
(DFunDef false "recFieldHoldsRejected" ((PVar "oracle") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "p")))
(DFunDef false "recFieldHoldsRejected" (PWild PWild) (EVar "False"))
(DTypeSig false "groupArity" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "Int")))
(DFunDef false "groupArity" ((PList)) (ELit (LInt 0)))
(DFunDef false "groupArity" ((PCons (PVar "c") PWild)) (EApp (EVar "listLen") (EApp (EVar "clausePats") (EVar "c"))))
(DTypeSig false "totalClauseRows" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "totalClauseRows" (PWild (PList)) (EListLit))
(DFunDef false "totalClauseRows" ((PVar "oracle") (PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EApp (EVar "clauseGuardsTotal") (EVar "oracle")) (EVar "c")) (EBinOp "::" (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PTuple") (EApp (EVar "clausePats") (EVar "c"))))) (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "groupByName" ((PVar "items")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EVar "bucketClauses") (EVar "items")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketFor") (EVar "n")) (EVar "buckets")))))) (EApp (EApp (EVar "firstSeenNames") (EVar "items")) (EVar "omEmpty"))))))
(DTypeAlias false "ClauseBuckets" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DTypeSig false "bucketClauses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "ClauseBuckets") (TyCon "ClauseBuckets"))))
(DFunDef false "bucketClauses" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bucketClauses" ((PCons (PTuple (PVar "n") (PVar "c")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bucketClauses") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "c") (EApp (EApp (EVar "bucketFor") (EVar "n")) (EVar "acc")))) (EVar "acc"))))
(DTypeSig false "bucketFor" (TyFun (TyCon "String") (TyFun (TyCon "ClauseBuckets") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "bucketFor" ((PVar "n") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "cs")) () (EVar "cs")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "firstSeenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "firstSeenNames" ((PList) PWild) (EListLit))
(DFunDef false "firstSeenNames" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "firstSeenNames") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "n") (EApp (EApp (EVar "firstSeenNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "letGroupWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "letGroupWarnings" ((PVar "oracle") (PVar "body")) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkLetBind") (EVar "oracle"))) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DTypeSig false "checkLetBind" (TyFun (TyCon "Oracle") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "checkLetBind" ((PVar "oracle") (PCon "LetBind" (PVar "name") (PVar "funclauses") (PVar "site") PWild)) (EApp (EApp (EVar "map") (EApp (EVar "locatedAt") (ELam (PWild) (EApp (EVar "Some") (EVar "site"))))) (EApp (EApp (EApp (EVar "checkGroup") (EVar "oracle")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "funClauseToClause")) (EVar "funclauses")))))
(DTypeSig false "funClauseToClause" (TyFun (TyCon "FunClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "funClauseToClause" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "collectLetBinds" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "collectLetBinds" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EVar "binds") (EApp (EApp (EVar "flatMap") (EVar "collectLetBindInner")) (EVar "binds"))) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DFunDef false "collectLetBinds" ((PCon "EApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "a")) (EApp (EVar "collectLetBinds") (EVar "b"))))
(DFunDef false "collectLetBinds" ((PCon "ELam" PWild (PVar "b"))) (EApp (EVar "collectLetBinds") (EVar "b")))
(DFunDef false "collectLetBinds" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e1")) (EApp (EVar "collectLetBinds") (EVar "e2"))))
(DFunDef false "collectLetBinds" ((PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EApp (EVar "flatMap") (EVar "collectArmBinds")) (EVar "arms"))))
(DFunDef false "collectLetBinds" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "c")) (EApp (EVar "collectLetBinds") (EVar "t"))) (EApp (EVar "collectLetBinds") (EVar "el"))))
(DFunDef false "collectLetBinds" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "a")) (EApp (EVar "collectLetBinds") (EVar "b"))))
(DFunDef false "collectLetBinds" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "collectLetBinds") (EVar "a")))
(DFunDef false "collectLetBinds" ((PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "a")) (EApp (EVar "collectLetBinds") (EVar "b"))))
(DFunDef false "collectLetBinds" ((PCon "EFieldAccess" (PVar "e0") PWild PWild)) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignBinds")) (EVar "fs")))
(DFunDef false "collectLetBinds" ((PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignBinds")) (EVar "fs"))))
(DFunDef false "collectLetBinds" ((PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignBinds")) (EVar "fs"))))
(DFunDef false "collectLetBinds" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EVar "collectLetBinds") (EVar "i"))))
(DFunDef false "collectLetBinds" ((PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "lo")) (EApp (EVar "collectLetBinds") (EVar "hi"))))
(DFunDef false "collectLetBinds" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "lo")) (EApp (EVar "collectLetBinds") (EVar "hi"))))
(DFunDef false "collectLetBinds" ((PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EVar "collectLetBinds") (EVar "lo"))) (EApp (EVar "collectLetBinds") (EVar "hi"))))
(DFunDef false "collectLetBinds" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "doStmtBinds")) (EVar "stmts")))
(DFunDef false "collectLetBinds" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "doStmtBinds")) (EVar "stmts")))
(DFunDef false "collectLetBinds" ((PCon "EAnnot" (PVar "e0") PWild)) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "flatMap") (EVar "interpBinds")) (EVar "parts")))
(DFunDef false "collectLetBinds" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EVar "guardArmBinds")) (EVar "arms")))
(DFunDef false "collectLetBinds" ((PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild))) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild))) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "collectLetBinds" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "collectLetBinds" ((PCon "EHeadAnnot" (PVar "e0") PWild)) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "kv")) (EBinOp "++" (EApp (EVar "collectLetBinds") (EApp (EVar "fst") (EVar "kv"))) (EApp (EVar "collectLetBinds") (EApp (EVar "snd") (EVar "kv")))))) (EVar "kvs")))
(DFunDef false "collectLetBinds" ((PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "collectLetBindInner" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "collectLetBindInner" ((PCon "LetBind" PWild (PVar "funclauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "funClauseBinds")) (EVar "funclauses")))
(DTypeSig false "funClauseBinds" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "funClauseBinds" ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "collectLetBinds") (EVar "body")))
(DTypeSig false "collectArmBinds" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "collectArmBinds" ((PCon "Arm" PWild (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBinds")) (EVar "gs")) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DTypeSig false "guardBinds" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "guardBinds" ((PCon "GBool" (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "guardBinds" ((PCon "GBind" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig false "guardArmBinds" (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "guardArmBinds" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBinds")) (EVar "gs")) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DTypeSig false "fieldAssignBinds" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "fieldAssignBinds" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig false "doStmtBinds" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "doStmtBinds" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "doStmtBinds" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "doStmtBinds" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "doStmtBinds" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig false "interpBinds" (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "interpBinds" ((PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "interpBinds" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig true "checkGuardExhaustivenessWith" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "checkGuardExhaustivenessWith" ((PVar "bound") (PVar "rejected") (PVar "oracleDecls") (PVar "checkDecls")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "exhaust.guards")))) (DoLet false false (PVar "decls") (EBinOp "++" (EVar "checkDecls") (EVar "oracleDecls"))) (DoLet false false (PVar "oracle") (ERecordUpdate (EApp (EApp (EVar "withSpellings") (EVar "decls")) (EApp (EVar "buildOracle") (EApp (EApp (EVar "map") (EVar "keyedByName")) (EVar "decls")))) ((fa "otherwiseBound" (EVar "bound")) (fa "rejectedCtor" (EVar "rejected"))))) (DoLet false false (PVar "split") (EApp (EVar "splitNames") (EApp (EApp (EVar "flatMap") (EVar "declRunName")) (EVar "checkDecls")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "clauses"))) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "checkGroup") (EVar "oracle")) (EVar "name")) (EVar "clauses")) (EApp (EApp (EVar "inOneRun") (EVar "split")) (EVar "name"))) (EApp (EVar "map") (EApp (EVar "locatedAt") (ELam (PWild) (EApp (EApp (EVar "topBindingSite") (EVar "name")) (EVar "checkDecls")))))))) (EApp (EVar "groupByName") (EApp (EVar "topFunDefClauses") (EVar "checkDecls")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "declBodyWarnings") (EVar "oracle"))) (EVar "checkDecls"))))))
(DTypeSig false "splitNames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "splitNames" ((PVar "runs")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "split") (PList)) (EVar "split")) (clause (PWild (PVar "seen") (PVar "split") (PCons (PCon "None") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (EVar "seen")) (EVar "split")) (EVar "rest"))) (clause ((PVar "prev") (PVar "seen") (PVar "split") (PCons (PCon "Some" (PVar "n")) (PVar "rest"))) (EBlock (DoLet false false (PVar "again") (EBinOp "&&" (EBinOp "/=" (EVar "prev") (EApp (EVar "Some") (EVar "n"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "n"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EIf (EVar "again") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "split")) (EVar "split"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (EVar "omEmpty")) (EVar "omEmpty")) (EVar "runs"))))
(DTypeSig false "declRunName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "declRunName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EVar "Some") (EVar "n"))))
(DFunDef false "declRunName" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (ELam ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))) (EVar "binds")))
(DFunDef false "declRunName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declRunName") (EVar "d")))
(DFunDef false "declRunName" (PWild) (EListLit (EVar "None")))
(DTypeSig false "inOneRun" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "inOneRun" ((PVar "split") (PVar "name") (PVar "warnings")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "split")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "code") PWild PWild)) (EBinOp "/=" (EVar "code") (EVar "WUnreachableClause")))) (EVar "warnings")) (EIf (EVar "otherwise") (EVar "warnings") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Oracle") (TyCon "Oracle"))))
(DFunDef false "withSpellings" ((PVar "decls") (PVar "oracle")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "flatMap") (EVar "declSpellings")) (EApp (EApp (EVar "filter") (EVar "hasConstructors")) (EApp (EApp (EVar "map") (EVar "bareDecl")) (EVar "decls"))))) (DoLet false false (PVar "keys") (EApp (EVar "oracleMap") (EVar "pairs"))) (DoLet false false (PVar "denoting") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "s") (PVar "k"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "s")) (EVar "keys")) (EApp (EVar "Some") (EVar "k"))))) (EVar "pairs"))) (DoLet false false (PVar "spellings") (EApp (EVar "oracleMap") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "s") (PVar "k"))) (ETuple (EVar "k") (EVar "s")))) (EVar "denoting")))) (DoExpr (ERecordUpdate (EVar "oracle") ((fa "spelledKeys" (EVar "keys")) (fa "keySpelling" (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "spellings"))))))))))
(DTypeSig false "declSpellings" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declSpellings" ((PRec "DData" ((rf "dataOrigin" None) (rf "dataCtors" None)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EApp (EVar "variantName") (EVar "v")) (EApp (EApp (EVar "ctorKey") (EVar "dataOrigin")) (EApp (EVar "declaredCtorName") (EApp (EVar "variantName") (EVar "v"))))))) (EVar "dataCtors")))
(DFunDef false "declSpellings" ((PRec "DNewtype" ((rf "newtypeOrigin" None) (rf "newtypeCtor" None)) true)) (EListLit (ETuple (EVar "newtypeCtor") (EApp (EApp (EVar "ctorKey") (EVar "newtypeOrigin")) (EApp (EVar "declaredCtorName") (EVar "newtypeCtor"))))))
(DFunDef false "declSpellings" (PWild) (EListLit))
(DTypeSig false "declaredCtorName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "declaredCtorName" ((PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EVar "last") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "c")))))
(DTypeSig false "keyedByName" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "keyedByName" ((PAs "d" (PRec "DData" ((rf "dataCtors" None)) true))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EApp (EApp (EVar "map") (ELam ((PCon "Variant" (PVar "n") (PVar "p"))) (EApp (EApp (EVar "Variant") (EApp (EVar "declaredCtorName") (EVar "n"))) (EVar "p")))) (EVar "dataCtors"))))))
(DFunDef false "keyedByName" ((PAs "d" (PRec "DNewtype" ((rf "newtypeCtor" None)) true))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeCtor" (EApp (EVar "declaredCtorName") (EVar "newtypeCtor"))))))
(DFunDef false "keyedByName" ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "keyedByName") (EVar "d"))))
(DFunDef false "keyedByName" ((PVar "d")) (EVar "d"))
(DTypeSig false "checkNamedGroup" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "checkNamedGroup" ((PVar "oracle") (PTuple (PVar "name") (PVar "clauses"))) (EApp (EApp (EVar "map") (EApp (EVar "locatedAt") (ELam (PWild) (EApp (EApp (EVar "findMap") (EVar "clauseLoc")) (EVar "clauses"))))) (EApp (EApp (EApp (EVar "checkGroup") (EVar "oracle")) (EVar "name")) (EVar "clauses"))))
(DTypeSig false "clauseLoc" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "clauseLoc" ((PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EVar "pats"))) (EApp (EVar "leftmostLoc") (EApp (EVar "underWhere") (EVar "body")))))
(DTypeSig true "checkGuardExhaustiveness" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "checkGuardExhaustiveness" ((PVar "prog")) (EApp (EApp (EVar "map") (EVar "warningMessage")) (EApp (EApp (EApp (EApp (EVar "checkGuardExhaustivenessWith") (EVar "otherwiseUnbound")) (ELam (PWild) (EVar "False"))) (EVar "prog")) (EVar "prog"))))
(DTypeSig false "warningMessage" (TyFun (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "String")))
(DFunDef false "warningMessage" ((PTuple PWild (PVar "msg") PWild)) (EVar "msg"))
(DTypeSig true "topFunDefClauses" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "topFunDefClauses" ((PList)) (EListLit))
(DFunDef false "topFunDefClauses" ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") PWild PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EApp (EVar "topFunDefClauses") (EVar "rest"))))
(DFunDef false "topFunDefClauses" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "letBindClauses")) (EVar "binds")) (EApp (EVar "topFunDefClauses") (EVar "rest"))))
(DFunDef false "topFunDefClauses" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "topFunDefClauses") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "topFunDefClauses" ((PCons PWild (PVar "rest"))) (EApp (EVar "topFunDefClauses") (EVar "rest")))
(DTypeSig false "letBindClauses" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "letBindClauses" ((PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "n") (EApp (EVar "funClauseToClause") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "topBindingSite" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "topBindingSite" ((PVar "name") (PVar "decls")) (EApp (EApp (EVar "findMap") (EBinOp "<<" (EApp (EVar "bindingSite") (EVar "name")) (EVar "bareDecl"))) (EVar "decls")))
(DTypeSig false "bindingSite" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "bindingSite" ((PVar "name") (PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "site") PWild)) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "bindingSite" ((PVar "name") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (ELam ((PCon "LetBind" PWild PWild (PVar "site") PWild)) (EVar "site"))) (EApp (EApp (EVar "find") (ELam ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EBinOp "==" (EVar "n") (EVar "name")))) (EVar "binds"))))
(DFunDef false "bindingSite" (PWild PWild) (EVar "None"))
(DTypeSig false "locatedAt" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "locatedAt" ((PVar "site") (PTuple (PVar "code") (PVar "msg") (PCon "None"))) (ETuple (EVar "code") (EVar "msg") (EApp (EVar "site") (ELit LUnit))))
(DFunDef false "locatedAt" (PWild (PVar "warning")) (EVar "warning"))
(DTypeSig false "declBodyWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkLetBind") (EVar "oracle"))) (EApp (EApp (EVar "flatMap") (EVar "collectLetBindInner")) (EVar "binds"))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PRec "DImpl" ((rf "methods" None)) true)) (EBlock (DoLet false false (PVar "clauses") (EApp (EVar "implClauses") (EVar "methods"))) (DoLet false false (PVar "split") (EApp (EVar "splitNames") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "c"))))) (EVar "clauses")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "cs"))) (EBinOp "|>" (EApp (EApp (EVar "checkNamedGroup") (EVar "oracle")) (ETuple (EVar "name") (EVar "cs"))) (EApp (EApp (EVar "inOneRun") (EVar "split")) (EVar "name"))))) (EApp (EVar "groupByName") (EVar "clauses"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "implMethodBodyWarnings") (EVar "oracle"))) (EVar "methods"))))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PRec "DInterface" ((rf "methods" None)) true)) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "checkNamedGroup") (EVar "oracle"))) (EApp (EVar "groupByName") (EApp (EVar "ifaceDefaultClauses") (EVar "methods")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "ifaceMethodWarnings") (EVar "oracle"))) (EVar "methods"))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declBodyWarnings") (EVar "oracle")) (EVar "d")))
(DFunDef false "declBodyWarnings" (PWild PWild) (EListLit))
(DTypeSig false "implClauses" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "implClauses" ((PList)) (EListLit))
(DFunDef false "implClauses" ((PCons (PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EApp (EVar "implClauses") (EVar "rest"))))
(DTypeSig false "ifaceDefaultClauses" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "ifaceDefaultClauses" ((PList)) (EListLit))
(DFunDef false "ifaceDefaultClauses" ((PCons (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "n") (EApp (EVar "funClauseToClause") (EVar "c"))))) (EVar "clauses")) (EApp (EVar "ifaceDefaultClauses") (EVar "rest"))))
(DFunDef false "ifaceDefaultClauses" ((PCons PWild (PVar "rest"))) (EApp (EVar "ifaceDefaultClauses") (EVar "rest")))
(DTypeSig false "implMethodBodyWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "implMethodBodyWarnings" ((PVar "oracle") (PCon "ImplMethod" PWild PWild (PVar "body"))) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DTypeSig false "ifaceMethodWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "ifaceMethodWarnings" (PWild (PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "ifaceMethodWarnings" ((PVar "oracle") (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EApp (EVar "snd") (EApp (EVar "funClauseToClause") (EVar "c")))))) (EVar "clauses")))
(DTypeSig true "exhaustToLinesWith" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "exhaustToLinesWith" ((PVar "bound") (PVar "oracleDecls") (PVar "checkDecls")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "warningMessage")) (EApp (EApp (EApp (EApp (EVar "checkGuardExhaustivenessWith") (EVar "bound")) (ELam (PWild) (EVar "False"))) (EVar "oracleDecls")) (EVar "checkDecls")))))
(DTypeSig true "exhaustToLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "exhaustToLines" ((PVar "prog")) (EApp (EApp (EApp (EVar "exhaustToLinesWith") (EVar "otherwiseUnbound")) (EVar "prog")) (EVar "prog")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "exhaust_search") ((mem "Search" false) (mem "newSearch" false) (mem "searchSpent" false) (mem "searchUseful" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("frontend" "ast") ((mem "patHasOr" false) (mem "patLoc" false) (mem "orElseLoc" false) (mem "variantName" false) (mem "variantArity" false) (mem "fieldName" false) (mem "Lit" true) (mem "Loc" false) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "bareDecl" false) (mem "Ns" true) (mem "TyConOrigin" true) (mem "TabKey" true) (mem "tabKeyOf" false) (mem "tabKeyName" false) (mem "identityName" false) (mem "ifaceIdentity" false) (mem "guardMissName" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "indexed" false) (mem "last" false) (mem "replicate" false) (mem "reverse" false) (mem "take" false) (mem "updateAt" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "listLen" false) (mem "reverseL" false) (mem "joinNl" false) (mem "joinWith" false) (mem "splitOnChar" false))))
(DTypeSig true "tupleCtorName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleCtorName" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "__tuple")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "__"))))
(DTypeSig false "tupleArityOfName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleArityOfName" ((PVar "c")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "c"))) (DoExpr (EApp (EApp (EVar "tupleArityCheck") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))))))
(DTypeSig false "tupleArityCheck" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tupleArityCheck" ((PVar "cs") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 9))) (EApp (EVar "charsPrefixTuple") (EVar "cs"))) (EApp (EApp (EVar "charsSuffixUnder") (EVar "cs")) (EVar "n"))) (EApp (EApp (EApp (EVar "parseDigits") (EVar "cs")) (ELit (LInt 7))) (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charsPrefixTuple" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "charsPrefixTuple" ((PVar "cs")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "_"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 1))) (EVar "cs")) (ELit (LChar "_")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 2))) (EVar "cs")) (ELit (LChar "t")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 3))) (EVar "cs")) (ELit (LChar "u")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 4))) (EVar "cs")) (ELit (LChar "p")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 5))) (EVar "cs")) (ELit (LChar "l")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 6))) (EVar "cs")) (ELit (LChar "e")))))
(DTypeSig false "charsSuffixUnder" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "charsSuffixUnder" ((PVar "cs") (PVar "n")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "_"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "_")))))
(DTypeSig false "parseDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "parseDigits" ((PVar "cs") (PVar "start") (PVar "end")) (EApp (EApp (EApp (EApp (EApp (EVar "parseDigitsGo") (EVar "cs")) (EVar "start")) (EVar "end")) (ELit (LInt 0))) (EVar "False")))
(DTypeSig false "parseDigitsGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "parseDigitsGo" ((PVar "cs") (PVar "i0") (PVar "end") (PVar "acc0") (PVar "seen0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc") (PVar "seen")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EIf (EVar "seen") (EApp (EVar "Some") (EVar "acc")) (EVar "None")) (EIf (EApp (EVar "isDigitC") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EApp (EVar "digitVal") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))) (EVar "True")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0")) (EVar "seen0"))))
(DTypeSig false "isDigitC" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigitC" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig false "digitVal" (TyFun (TyCon "Char") (TyCon "Int")))
(DFunDef false "digitVal" ((PVar "c")) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (EApp (EVar "charCode") (ELit (LChar "0")))))
(DTypeSig true "ctorKey" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ctorKey" ((PCon "OriginModule" (PVar "m")) (PVar "name")) (EApp (EApp (EVar "ifaceIdentity") (EApp (EVar "OriginModule") (EVar "m"))) (EVar "name")))
(DFunDef false "ctorKey" (PWild (PVar "name")) (EVar "name"))
(DTypeSig false "patCtorKey" (TyFun (TyCon "Oracle") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "patCtorKey" ((PVar "oracle") (PCon "OriginUnresolved") (PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "spelledKeys"))))
(DFunDef false "patCtorKey" (PWild (PVar "origin") (PVar "c")) (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c")))
(DData Public "Oracle" () ((variant "Oracle" (ConNamed (field "typeCtors" (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "String")))) (field "ctorArity" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ctorFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ctorSiblings" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "scanOr" (TyCon "Bool")) (field "search" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Search")))) (field "stepsLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "otherwiseBound" (TyFun (TyCon "Unit") (TyCon "Bool"))) (field "rejectedCtor" (TyFun (TyCon "String") (TyCon "Bool"))) (field "spelledKeys" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "keySpelling" (TyFun (TyCon "String") (TyCon "String")))))) ())
(DTypeSig true "otherwiseUnbound" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "otherwiseUnbound" ((PLit LUnit)) (EVar "False"))
(DTypeSig false "builtinOracleCache" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Oracle"))))
(DFunDef false "builtinOracleCache" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "builtinOracle" (TyFun (TyCon "Unit") (TyCon "Oracle")))
(DFunDef false "builtinOracle" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "builtinOracleCache")) (arm (PCon "Some" (PVar "oracle")) () (EVar "oracle")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "oracle") (EApp (EVar "buildOracle") (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "builtinOracleCache")) (EApp (EVar "Some") (EVar "oracle")))) (DoExpr (EVar "oracle"))))))
(DTypeSig true "buildOracle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Oracle")))
(DFunDef false "buildOracle" ((PVar "decls")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "exhaust.oracle")))) (DoLet false false (PVar "prog") (EApp (EApp (EMethodRef "filter") (EVar "hasConstructors")) (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EVar "decls")))) (DoExpr (ERecordCreate "Oracle" ((fa "typeCtors" (EApp (EApp (EVar "addAbsentTab") (EVar "Map.empty")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataTypeCtors") (EVar "d")) (EApp (EVar "newtypeTypeCtors") (EVar "d"))))) (EVar "prog")) (EVar "builtinTypeCtors")))) (fa "ctorArity" (EApp (EVar "oracleMap") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataArity") (EVar "d")) (EApp (EVar "newtypeArity") (EVar "d"))))) (EVar "prog")) (EVar "builtinArity")))) (fa "ctorFields" (EApp (EVar "oracleMap") (EApp (EApp (EDictApp "flatMap") (EVar "dataCtorFields")) (EVar "prog")))) (fa "ctorSiblings" (EApp (EVar "oracleMap") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataSiblings") (EVar "d")) (EApp (EVar "newtypeSiblings") (EVar "d"))))) (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "rowSiblings")) (EVar "builtinTypeCtors"))))) (fa "scanOr" (EVar "True")) (fa "search" (EApp (EVar "Ref") (EVar "None"))) (fa "stepsLeft" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "otherwiseBound" (EVar "otherwiseUnbound")) (fa "rejectedCtor" (ELam (PWild) (EVar "False"))) (fa "spelledKeys" (EVar "omEmpty")) (fa "keySpelling" (EVar "identity")))))))
(DTypeSig false "hasConstructors" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "hasConstructors" ((PRec "DData" () false)) (EVar "True"))
(DFunDef false "hasConstructors" ((PRec "DNewtype" () false)) (EVar "True"))
(DFunDef false "hasConstructors" (PWild) (EVar "False"))
(DData Abstract "OracleAcc" () ((variant "OracleAcc" (ConNamed (field "oaTypeCtors" (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "String")))) (field "oaArity" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "oaFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "oaSiblings" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig true "oracleAccEmpty" (TyCon "OracleAcc"))
(DFunDef false "oracleAccEmpty" () (ERecordCreate "OracleAcc" ((fa "oaTypeCtors" (EVar "Map.empty")) (fa "oaArity" (EVar "omEmpty")) (fa "oaFields" (EVar "omEmpty")) (fa "oaSiblings" (EVar "omEmpty")))))
(DTypeSig true "oracleAccExtend" (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "OracleAcc"))))
(DFunDef false "oracleAccExtend" ((PVar "acc") (PVar "ds")) (ERecordCreate "OracleAcc" ((fa "oaTypeCtors" (EApp (EApp (EVar "addAbsentTab") (EFieldAccess (EVar "acc") "oaTypeCtors")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataTypeCtors") (EVar "d")) (EApp (EVar "newtypeTypeCtors") (EVar "d"))))) (EVar "ds")))) (fa "oaArity" (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaArity")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataArity") (EVar "d")) (EApp (EVar "newtypeArity") (EVar "d"))))) (EVar "ds")))) (fa "oaFields" (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaFields")) (EApp (EApp (EDictApp "flatMap") (EVar "dataCtorFields")) (EVar "ds")))) (fa "oaSiblings" (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaSiblings")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataSiblings") (EVar "d")) (EApp (EVar "newtypeSiblings") (EVar "d"))))) (EVar "ds")))))))
(DTypeSig false "addAbsent" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "addAbsent" ((PVar "m") (PList)) (EVar "m"))
(DFunDef false "addAbsent" ((PVar "m") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "m")) (EApp (EApp (EVar "addAbsent") (EVar "m")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "addAbsent") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EVar "m"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addAbsentTab" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "a"))) (TyApp (TyApp (TyCon "Map.Map") (TyCon "TabKey")) (TyVar "a")))))
(DFunDef false "addAbsentTab" ((PVar "m") (PList)) (EVar "m"))
(DFunDef false "addAbsentTab" ((PVar "m") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "Map.has") (EVar "k")) (EVar "m")) (EApp (EApp (EVar "addAbsentTab") (EVar "m")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "addAbsentTab") (EApp (EApp (EApp (EVar "Map.insert") (EVar "k")) (EVar "v")) (EVar "m"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "buildOracleOver" (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Oracle"))))
(DFunDef false "buildOracleOver" ((PVar "acc") (PVar "front")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "exhaust.oracle")))) (DoExpr (ERecordCreate "Oracle" ((fa "typeCtors" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "row")) (EApp (EApp (EApp (EVar "Map.insert") (EApp (EVar "fst") (EVar "row"))) (EApp (EVar "snd") (EVar "row"))) (EVar "m")))) (EApp (EApp (EVar "addAbsentTab") (EFieldAccess (EVar "acc") "oaTypeCtors")) (EVar "builtinTypeCtors"))) (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataTypeCtors") (EVar "d")) (EApp (EVar "newtypeTypeCtors") (EVar "d"))))) (EVar "front"))))) (fa "ctorArity" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataArity") (EVar "d")) (EApp (EVar "newtypeArity") (EVar "d"))))) (EVar "front")))) (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaArity")) (EVar "builtinArity")))) (fa "ctorFields" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (EVar "dataCtorFields")) (EVar "front")))) (EFieldAccess (EVar "acc") "oaFields"))) (fa "ctorSiblings" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBinOp "++" (EApp (EVar "dataSiblings") (EVar "d")) (EApp (EVar "newtypeSiblings") (EVar "d"))))) (EVar "front")))) (EApp (EApp (EVar "addAbsent") (EFieldAccess (EVar "acc") "oaSiblings")) (EApp (EApp (EDictApp "flatMap") (EVar "rowSiblings")) (EVar "builtinTypeCtors"))))) (fa "scanOr" (EVar "True")) (fa "search" (EApp (EVar "Ref") (EVar "None"))) (fa "stepsLeft" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "otherwiseBound" (EVar "otherwiseUnbound")) (fa "rejectedCtor" (ELam (PWild) (EVar "False"))) (fa "spelledKeys" (EVar "omEmpty")) (fa "keySpelling" (EVar "identity")))))))
(DTypeSig true "oracleForPats" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Oracle"))))
(DFunDef false "oracleForPats" ((PVar "oracle") (PVar "pats")) (ERecordUpdate (EVar "oracle") ((fa "scanOr" (EApp (EApp (EVar "anyList") (EVar "patHasOr")) (EVar "pats"))) (fa "search" (EApp (EVar "Ref") (EVar "None"))))))
(DTypeSig false "oracleMap" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "oracleMap" ((PVar "pairs")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "omEmpty")))
(DTypeSig false "builtinTypeCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "builtinTypeCtors" () (EListLit (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (ELit (LString "Bool"))) (EListLit (ELit (LString "True")) (ELit (LString "False")))) (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (ELit (LString "List"))) (EListLit (EVar "listConsCtor") (EVar "listNilCtor"))) (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (ELit (LString "Unit"))) (EListLit (EVar "unitCtor")))))
(DTypeSig false "listNilCtor" (TyCon "String"))
(DFunDef false "listNilCtor" () (ELit (LString "[]")))
(DTypeSig false "listConsCtor" (TyCon "String"))
(DFunDef false "listConsCtor" () (ELit (LString "::")))
(DTypeSig false "unitCtor" (TyCon "String"))
(DFunDef false "unitCtor" () (ELit (LString "()")))
(DTypeSig false "builtinArity" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "builtinArity" () (EListLit (ETuple (ELit (LString "True")) (ELit (LInt 0))) (ETuple (ELit (LString "False")) (ELit (LInt 0))) (ETuple (EVar "listConsCtor") (ELit (LInt 2))) (ETuple (EVar "listNilCtor") (ELit (LInt 0))) (ETuple (EVar "unitCtor") (ELit (LInt 0)))))
(DTypeSig false "dataTypeCtors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dataTypeCtors" ((PRec "DData" ((rf "dataName" (PVar "tyname")) (rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EListLit (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "tyname")) (EApp (EApp (EVar "variantKeys") (EVar "origin")) (EVar "variants")))))
(DFunDef false "dataTypeCtors" (PWild) (EListLit))
(DTypeSig false "variantKeys" (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "variantKeys" ((PVar "origin")) (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EApp (EVar "variantName") (EVar "v"))))))
(DTypeSig false "dataSiblings" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dataSiblings" ((PRec "DData" ((rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "variantKeys") (EVar "origin")) (EVar "variants"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "keys")))) (EVar "keys")))))
(DFunDef false "dataSiblings" (PWild) (EListLit))
(DTypeSig false "newtypeSiblings" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "newtypeSiblings" ((PRec "DNewtype" ((rf "newtypeOrigin" (PVar "origin")) (rf "newtypeCtor" (PVar "c"))) false)) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c"))) (DoExpr (EListLit (ETuple (EVar "key") (EListLit (EVar "key")))))))
(DFunDef false "newtypeSiblings" (PWild) (EListLit))
(DTypeSig false "rowSiblings" (TyFun (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rowSiblings" ((PTuple PWild (PVar "names"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "names")))) (EVar "names")))
(DTypeSig false "dataArity" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "dataArity" ((PRec "DData" ((rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBlock (DoLet false false (PTuple (PVar "name") (PVar "arity")) (EApp (EVar "variantArity") (EVar "v"))) (DoExpr (ETuple (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "name")) (EVar "arity")))))) (EVar "variants")))
(DFunDef false "dataArity" (PWild) (EListLit))
(DTypeSig false "newtypeTypeCtors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "newtypeTypeCtors" ((PRec "DNewtype" ((rf "newtypeName" (PVar "tyname")) (rf "newtypeOrigin" (PVar "origin")) (rf "newtypeCtor" (PVar "c"))) false)) (EListLit (ETuple (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "origin")) (EVar "tyname")) (EListLit (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c"))))))
(DFunDef false "newtypeTypeCtors" (PWild) (EListLit))
(DTypeSig false "newtypeArity" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "newtypeArity" ((PRec "DNewtype" ((rf "newtypeOrigin" (PVar "origin")) (rf "newtypeCtor" (PVar "c"))) false)) (EListLit (ETuple (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "c")) (ELit (LInt 1)))))
(DFunDef false "newtypeArity" (PWild) (EListLit))
(DTypeSig false "dataCtorFields" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dataCtorFields" ((PRec "DData" ((rf "dataOrigin" (PVar "origin")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "variantCtorFields") (EVar "origin"))) (EVar "variants")))
(DFunDef false "dataCtorFields" (PWild) (EListLit))
(DTypeSig false "variantCtorFields" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "variantCtorFields" ((PVar "origin") (PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fs") PWild))) (EListLit (ETuple (EApp (EApp (EVar "ctorKey") (EVar "origin")) (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "fieldName")) (EVar "fs")))))
(DFunDef false "variantCtorFields" (PWild PWild) (EListLit))
(DTypeSig false "oGetCtorFields" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oGetCtorFields" ((PVar "oracle") (PVar "c")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "ctorFields")))
(DTypeSig true "oGetCtors" (TyFun (TyCon "Oracle") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oGetCtors" ((PVar "oracle") (PVar "t")) (EMatch (EApp (EVar "tupleArityOfName") (EApp (EVar "tabKeyName") (EVar "t"))) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EListLit (EApp (EVar "tabKeyName") (EVar "t"))))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EVar "Map.get") (EVar "t")) (EFieldAccess (EVar "oracle") "typeCtors")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "oGetArity" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "oGetArity" ((PVar "oracle") (PVar "c")) (EMatch (EApp (EVar "tupleArityOfName") (EVar "c")) (arm (PCon "Some" (PVar "a")) () (EVar "a")) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "ctorArity"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "desugarPat" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "desugarPat" (PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "desugarPat" (PWild (PAs "p" (PCon "PVar" (PVar "name") PWild PWild))) (EIf (EBinOp "==" (EVar "name") (EVar "guardMissName")) (EVar "p") (EVar "PWild")))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PCon "LBool" (PCon "True")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "True"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PCon "LBool" (PCon "False")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "False"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PCon "LUnit"))) (EApp (EApp (EApp (EVar "PCon") (EVar "unitCtor")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" (PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EVar "tupleCtorName") (EApp (EVar "listLen") (EVar "ps")))) (EVar "OriginBuiltin")) (EApp (EApp (EMethodRef "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "ps"))))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EApp (EApp (EVar "patCtorKey") (EVar "oracle")) (EVar "org")) (EVar "c"))) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "args"))))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "PCon") (EVar "listConsCtor")) (EVar "OriginBuiltin")) (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "h")) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "t")))))
(DFunDef false "desugarPat" (PWild (PCon "PList" (PList))) (EApp (EApp (EApp (EVar "PCon") (EVar "listNilCtor")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PList" (PCons (PVar "h") (PVar "rest")))) (EApp (EApp (EApp (EVar "PCon") (EVar "listConsCtor")) (EVar "OriginBuiltin")) (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "h")) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PList") (EVar "rest"))))))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p")))
(DFunDef false "desugarPat" ((PVar "oracle") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p")))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EApp (EApp (EApp (EApp (EVar "desugarRecPat") (EVar "oracle")) (EApp (EApp (EApp (EVar "patCtorKey") (EVar "oracle")) (EVar "org")) (EVar "name"))) (EVar "org")) (EVar "fields")))
(DFunDef false "desugarPat" (PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "desugarPat" ((PVar "oracle") (PCon "POr" (PVar "alts"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "alts"))))
(DTypeSig false "desugarRecPat" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Pat"))))))
(DFunDef false "desugarRecPat" ((PVar "oracle") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EVar "oGetCtorFields") (EVar "oracle")) (EVar "name")) (arm (PCon "None") () (EVar "PWild")) (arm (PCon "Some" (PVar "fieldOrder")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "RecPatField" (PVar "f") PWild PWild (PVar "mPat"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "mPat")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "fields")))) (DoExpr (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "lookupRecField") (EVar "oracle")) (EVar "written"))) (EVar "fieldOrder"))))))))
(DTypeSig false "lookupRecField" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Pat"))) (TyFun (TyCon "String") (TyCon "Pat")))))
(DFunDef false "lookupRecField" ((PVar "oracle") (PVar "fields") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "fields")) (arm (PCon "None") () (EVar "PWild")) (arm (PCon "Some" (PCon "None")) () (EVar "PWild")) (arm (PCon "Some" (PCon "Some" (PVar "p"))) () (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p")))))
(DTypeSig false "specializeCon" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "specializeCon" ((PVar "c") (PVar "arity") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "row") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "specConRow") (EVar "c")) (EVar "arity")) (EVar "row")) (arm (PCon "Some" (PVar "r")) () (EBinOp "::" (EVar "r") (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "rows"))))
(DTypeSig false "specConRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "specConRow" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "specConRow" ((PVar "c") PWild (PCons (PCon "PCon" (PVar "c2") PWild (PVar "args")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "c2") (EVar "c")) (EApp (EVar "Some") (EBinOp "++" (EVar "args") (EVar "rest"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "specConRow" (PWild (PVar "arity") (PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) (PVar "rest"))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")) (EVar "rest"))))
(DFunDef false "specConRow" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "specializeLit" (TyFun (TyCon "Lit") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "specializeLit" (PWild (PList)) (EListLit))
(DFunDef false "specializeLit" ((PVar "l") (PCons (PVar "row") (PVar "rest"))) (EMatch (EApp (EApp (EVar "specLitRow") (EVar "l")) (EVar "row")) (arm (PCon "Some" (PVar "r")) () (EBinOp "::" (EVar "r") (EApp (EApp (EVar "specializeLit") (EVar "l")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "specializeLit") (EVar "l")) (EVar "rest")))))
(DTypeSig false "specLitRow" (TyFun (TyCon "Lit") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "specLitRow" (PWild (PList)) (EVar "None"))
(DFunDef false "specLitRow" ((PVar "l") (PCons (PCon "PLit" (PVar "l2")) (PVar "rest"))) (EIf (EApp (EApp (EVar "litEq") (EVar "l2")) (EVar "l")) (EApp (EVar "Some") (EVar "rest")) (EVar "None")))
(DFunDef false "specLitRow" (PWild (PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) (PVar "rest"))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "specLitRow" (PWild PWild) (EVar "None"))
(DTypeSig false "litEq" (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyCon "Bool"))))
(DFunDef false "litEq" ((PCon "LInt" (PVar "a")) (PCon "LInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LFloat" (PVar "a")) (PCon "LFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LString" (PVar "a")) (PCon "LString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LChar" (PVar "a")) (PCon "LChar" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LByte" (PVar "a")) (PCon "LByte" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LByte" (PVar "a")) (PCon "LInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LInt" (PVar "a")) (PCon "LByte" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LBool" (PVar "a")) (PCon "LBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "litEq" ((PCon "LUnit") (PCon "LUnit")) (EVar "True"))
(DFunDef false "litEq" ((PCon "LU64" (PVar "ah") (PVar "al")) (PCon "LU64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "litEq" ((PCon "LI64" (PVar "ah") (PVar "al")) (PCon "LI64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "litEq" (PWild PWild) (EVar "False"))
(DTypeSig false "defaultMatrix" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "defaultMatrix" ((PList)) (EListLit))
(DFunDef false "defaultMatrix" ((PCons (PVar "row") (PVar "rest"))) (EMatch (EApp (EVar "defRow") (EVar "row")) (arm (PCon "Some" (PVar "r")) () (EBinOp "::" (EVar "r") (EApp (EVar "defaultMatrix") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "defaultMatrix") (EVar "rest")))))
(DTypeSig false "defRow" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "defRow" ((PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) (PVar "rest"))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "defRow" (PWild) (EVar "None"))
(DTypeSig false "headCtors" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "headCtors" ((PList)) (EListLit))
(DFunDef false "headCtors" ((PCons (PCons (PCon "PCon" (PVar "c") PWild PWild) PWild) (PVar "rest"))) (EBinOp "::" (EVar "c") (EApp (EVar "headCtors") (EVar "rest"))))
(DFunDef false "headCtors" ((PCons PWild (PVar "rest"))) (EApp (EVar "headCtors") (EVar "rest")))
(DTypeSig false "columnCtors" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "columnCtors" ((PVar "oracle") (PCon "Some" (PVar "t")) PWild) (EApp (EApp (EVar "oGetCtors") (EVar "oracle")) (EVar "t")))
(DFunDef false "columnCtors" ((PVar "oracle") (PCon "None") (PVar "pmat")) (EApp (EApp (EVar "siblingsOfHeads") (EVar "oracle")) (EApp (EVar "headCtors") (EVar "pmat"))))
(DTypeSig true "oGetCtorSiblings" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oGetCtorSiblings" ((PVar "oracle") (PVar "c")) (EMatch (EApp (EVar "tupleArityOfName") (EVar "c")) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EListLit (EVar "c")))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "oracle") "ctorSiblings")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "siblingsOfHeads" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "siblingsOfHeads" (PWild (PList)) (EVar "None"))
(DFunDef false "siblingsOfHeads" ((PVar "oracle") (PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EVar "oGetCtorSiblings") (EVar "oracle")) (EVar "c")) (arm (PCon "Some" (PVar "names")) () (EApp (EVar "Some") (EVar "names"))) (arm (PCon "None") () (EApp (EApp (EVar "siblingsOfHeads") (EVar "oracle")) (EVar "cs")))))
(DTypeSig true "useful" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "useful" (PWild PWild (PList) PWild) (EVar "True"))
(DFunDef false "useful" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PVar "query")) (EMatch (EUnOp "!" (EFieldAccess (EVar "oracle") "search")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EVar "searchUseful") (EVar "s")) (EVar "pmat")) (EVar "query"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "stepsLeft")) (EApp (EVar "directSteps") (EVar "pmat")))) (DoLet false false (PVar "answer") (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "query"))) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 0))) (EVar "answer") (EApp (EApp (EApp (EVar "searchUseful") (EApp (EVar "startSearch") (EVar "oracle"))) (EVar "pmat")) (EVar "query"))))))))
(DTypeSig false "directSteps" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Int")))
(DFunDef false "directSteps" ((PVar "pmat")) (EBinOp "+" (ELit (LInt 10000)) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "listLen") (EVar "pmat")))))
(DTypeSig false "startSearch" (TyFun (TyCon "Oracle") (TyCon "Search")))
(DFunDef false "startSearch" ((PVar "oracle")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EApp (EVar "newSearch") (EApp (EVar "oGetArity") (EVar "oracle"))) (EApp (EVar "oGetCtorSiblings") (EVar "oracle"))) (EVar "searchBudget"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "search")) (EApp (EVar "Some") (EVar "s")))) (DoExpr (EVar "s"))))
(DTypeSig false "searchBudget" (TyCon "Int"))
(DFunDef false "searchBudget" () (ELit (LInt 20000000)))
(DTypeSig false "usefulIn" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulIn" (PWild PWild (PList) PWild) (EVar "True"))
(DFunDef false "usefulIn" (PWild PWild (PCons PWild PWild) (PList)) (EVar "False"))
(DFunDef false "usefulIn" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PCons (PVar "h") (PVar "restQ"))) (EIf (EBinOp "<=" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 0))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "stepsLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "usefulHead") (EVar "oracle")) (EVar "col0")) (EApp (EApp (EVar "expandOrHeads") (EVar "oracle")) (EVar "pmat"))) (EVar "h")) (EVar "restQ")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "expandOrHeads" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "expandOrHeads" ((PVar "oracle") (PVar "pmat")) (EIf (EBinOp "&&" (EFieldAccess (EVar "oracle") "scanOr") (EApp (EApp (EVar "anyList") (EVar "isOrHead")) (EVar "pmat"))) (EApp (EVar "expandOrRows") (EVar "pmat")) (EIf (EVar "otherwise") (EVar "pmat") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isOrHead" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isOrHead" ((PCons (PCon "POr" PWild) PWild)) (EVar "True"))
(DFunDef false "isOrHead" (PWild) (EVar "False"))
(DTypeSig false "expandOrRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "expandOrRows" ((PList)) (EListLit))
(DFunDef false "expandOrRows" ((PCons (PCons (PCon "POr" (PVar "alts")) (PVar "tl")) (PVar "rows"))) (EApp (EVar "expandOrRows") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "$sec$s") (EVar "tl")))) (EVar "alts")) (EVar "rows"))))
(DFunDef false "expandOrRows" ((PCons (PVar "row") (PVar "rows"))) (EBinOp "::" (EVar "row") (EApp (EVar "expandOrRows") (EVar "rows"))))
(DTypeSig false "usefulHead" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))))
(DFunDef false "usefulHead" ((PVar "oracle") PWild (PVar "pmat") (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EApp (EApp (EVar "specializeCon") (EVar "c")) (EApp (EVar "listLen") (EVar "args"))) (EVar "pmat"))) (EBinOp "++" (EVar "args") (EVar "restQ"))))
(DFunDef false "usefulHead" ((PVar "oracle") PWild (PVar "pmat") (PCon "PLit" (PVar "l")) (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EApp (EVar "specializeLit") (EVar "l")) (EVar "pmat"))) (EVar "restQ")))
(DFunDef false "usefulHead" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PCon "POr" (PVar "alts")) (PVar "restQ")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EBinOp "::" (EVar "a") (EVar "restQ"))))) (EVar "alts")))
(DFunDef false "usefulHead" ((PVar "oracle") (PVar "col0") (PVar "pmat") PWild (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulWild") (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "restQ")))
(DTypeSig false "usefulWild" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulWild" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulWildCtors") (EVar "oracle")) (EApp (EApp (EApp (EVar "columnCtors") (EVar "oracle")) (EVar "col0")) (EVar "pmat"))) (EVar "pmat")) (EVar "restQ")))
(DTypeSig false "usefulWildCtors" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulWildCtors" ((PVar "oracle") (PCon "None") (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EVar "restQ")))
(DFunDef false "usefulWildCtors" ((PVar "oracle") (PCon "Some" (PVar "ctors")) (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EVar "usefulCovered") (EVar "oracle")) (EVar "ctors")) (EVar "pmat")) (EVar "restQ")))
(DTypeSig false "usefulCovered" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))))
(DFunDef false "usefulCovered" ((PVar "oracle") (PVar "ctors") (PVar "pmat") (PVar "restQ")) (EApp (EApp (EApp (EApp (EApp (EVar "usefulBuckets") (EVar "oracle")) (EVar "ctors")) (EVar "pmat")) (EVar "restQ")) (EApp (EApp (EVar "headBuckets") (EVar "pmat")) (EVar "omEmpty"))))
(DTypeSig false "usefulBuckets" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyCon "Bool")))))))
(DFunDef false "usefulBuckets" ((PVar "oracle") (PVar "ctors") (PVar "pmat") (PVar "restQ") (PVar "buckets")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allCovered") (EVar "ctors")) (EVar "buckets"))) (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EVar "restQ")) (EIf (EApp (EVar "anyWildHead") (EVar "pmat")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "usefulBranch") (EVar "oracle")) (EVar "pmat")) (EVar "restQ"))) (EVar "ctors")) (EIf (EVar "otherwise") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "usefulBranchIn") (EVar "oracle")) (EVar "buckets")) (EVar "restQ"))) (EVar "ctors")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "headBuckets" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "headBuckets" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "headBuckets" ((PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "headBuckets") (EVar "rest")) (EApp (EApp (EVar "headBucketRow") (EVar "row")) (EVar "acc"))))
(DTypeSig false "headBucketRow" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))))
(DFunDef false "headBucketRow" ((PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "tl")) (PVar "acc")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EBinOp "::" (EBinOp "++" (EVar "args") (EVar "tl")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "acc"))))) (EVar "acc")))
(DFunDef false "headBucketRow" (PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "anyWildHead" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Bool")))
(DFunDef false "anyWildHead" ((PList)) (EVar "False"))
(DFunDef false "anyWildHead" ((PCons (PCons (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild)) PWild) PWild)) (EVar "True"))
(DFunDef false "anyWildHead" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyWildHead") (EVar "rest")))
(DTypeSig false "allCovered" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyCon "Bool"))))
(DFunDef false "allCovered" ((PVar "ctors") (PVar "buckets")) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "buckets")))) (EVar "ctors")))
(DTypeSig false "usefulBranch" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "usefulBranch" ((PVar "oracle") (PVar "pmat") (PVar "restQ") (PVar "c")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EApp (EApp (EApp (EVar "specializeCon") (EVar "c")) (EVar "a")) (EVar "pmat"))) (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "a")) (EVar "PWild")) (EVar "restQ"))))))
(DTypeSig false "usefulBranchIn" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "usefulBranchIn" ((PVar "oracle") (PVar "buckets") (PVar "restQ") (PVar "c")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (DoLet false false (PVar "rows") (EApp (EVar "reverseL") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "buckets"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "usefulIn") (EVar "oracle")) (EVar "None")) (EVar "rows")) (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "a")) (EVar "PWild")) (EVar "restQ"))))))
(DTypeSig true "patUnreachable" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Pat") (TyCon "Bool"))))))
(DFunDef false "patUnreachable" (PWild PWild PWild (PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patUnreachable" ((PVar "oracle") (PVar "col0") (PVar "precMatrix") (PVar "qpat")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EVar "col0")) (EVar "precMatrix")) (EListLit (EVar "qpat")))))
(DData Public "HeadRows" () ((variant "HeadRows" (ConNamed (field "hrKeys" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows")))) (field "hrUnkeyed" (TyCon "Bool"))))) ())
(DTypeSig true "noHeadRows" (TyCon "HeadRows"))
(DFunDef false "noHeadRows" () (ERecordCreate "HeadRows" ((fa "hrKeys" (EVar "omEmpty")) (fa "hrUnkeyed" (EVar "False")))))
(DTypeSig true "noteHeads" (TyFun (TyCon "Pat") (TyFun (TyCon "HeadRows") (TyCon "HeadRows"))))
(DFunDef false "noteHeads" ((PCon "POr" (PVar "alts")) (PVar "heads")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "h") (PVar "a")) (EApp (EApp (EVar "noteHeads") (EVar "a")) (EVar "h")))) (EVar "heads")) (EVar "alts")))
(DFunDef false "noteHeads" ((PVar "p") (PVar "heads")) (EMatch (EApp (EVar "headKey") (EVar "p")) (arm (PCon "None") () (ERecordUpdate (EVar "heads") ((fa "hrUnkeyed" (EVar "True"))))) (arm (PCon "Some" (PVar "key")) () (EBlock (DoLet false false (PVar "args") (EApp (EVar "ctorArgs") (EVar "p"))) (DoLet false false (PVar "below") (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "heads") "hrKeys")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "noHeadRows"))) (EVar "args"))))) (DoExpr (ERecordUpdate (EVar "heads") ((fa "hrKeys" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EVar "noteArgs") (EVar "args")) (EVar "below"))) (EFieldAccess (EVar "heads") "hrKeys"))))))))))
(DTypeSig false "noteArgs" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "HeadRows")) (TyApp (TyCon "List") (TyCon "HeadRows")))))
(DFunDef false "noteArgs" (PWild (PList)) (EListLit))
(DFunDef false "noteArgs" ((PList) (PVar "below")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "h")) (ERecordUpdate (EVar "h") ((fa "hrUnkeyed" (EVar "True")))))) (EVar "below")))
(DFunDef false "noteArgs" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "h") (PVar "hs"))) (EBinOp "::" (EApp (EApp (EVar "noteHeads") (EVar "p")) (EVar "h")) (EApp (EApp (EVar "noteArgs") (EVar "ps")) (EVar "hs"))))
(DTypeSig false "ctorArgs" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "ctorArgs" ((PCon "PCon" PWild PWild (PVar "args"))) (EVar "args"))
(DFunDef false "ctorArgs" (PWild) (EListLit))
(DTypeSig true "escapesHeads" (TyFun (TyCon "HeadRows") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "escapesHeads" ((PVar "heads") (PVar "p")) (EIf (EFieldAccess (EVar "heads") "hrUnkeyed") (EVar "False") (EIf (EVar "otherwise") (EMatch (EVar "p") (arm (PCon "POr" (PVar "alts")) () (EApp (EApp (EVar "anyList") (EApp (EVar "escapesHeads") (EVar "heads"))) (EVar "alts"))) (arm PWild () (EMatch (EApp (EVar "headKey") (EVar "p")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "key")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "heads") "hrKeys")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "below")) () (EApp (EApp (EVar "anyEscapes") (EVar "below")) (EApp (EVar "ctorArgs") (EVar "p"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "anyEscapes" (TyFun (TyApp (TyCon "List") (TyCon "HeadRows")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))
(DFunDef false "anyEscapes" ((PCons (PVar "h") (PVar "hs")) (PCons (PVar "p") (PVar "ps"))) (EBinOp "||" (EApp (EApp (EVar "escapesHeads") (EVar "h")) (EVar "p")) (EApp (EApp (EVar "anyEscapes") (EVar "hs")) (EVar "ps"))))
(DFunDef false "anyEscapes" (PWild PWild) (EVar "False"))
(DTypeSig true "headKey" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headKey" ((PCon "PCon" (PVar "c") PWild PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "con ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (POr (PCon "LInt" (PVar "n")) (PCon "LByte" (PVar "n"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "int ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (PCon "LChar" (PVar "c")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "char ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "string ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))))
(DFunDef false "headKey" ((PCon "PLit" (POr (PCon "LFloat" PWild) (PCon "LBool" PWild) (PCon "LUnit") (PCon "LU64" PWild PWild) (PCon "LI64" PWild PWild)))) (EVar "None"))
(DFunDef false "headKey" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "PAs" PWild PWild PWild PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "POr" PWild) (PCon "PLoc" PWild PWild))) (EVar "None"))
(DData Public "DeadAlt" () ((variant "DeadAlt" (ConPos (TyCon "Bool") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "DeadAlt")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeadAlt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DeadAlt" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "DeadAlt")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeadAlt" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DeadAlt ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "unreachableAlts" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "DeadAlt") (TyApp (TyCon "Option") (TyCon "Loc"))))))))))
(DFunDef false "unreachableAlts" ((PVar "oracle") (PVar "col0") (PVar "precMatrix") (PVar "unguarded") (PVar "pat")) (ELetGroup ((lgb "deadIn" (clause ((PVar "nested") (PVar "place") (PVar "covered") (PCon "POr" (PVar "alts"))) (EApp (EApp (EApp (EApp (EApp (EVar "deadFrom") (EVar "nested")) (EVar "place")) (ELit (LInt 1))) (EVar "covered")) (EVar "alts"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "deadAmong") (EBinOp ">>" (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "place"))) (EVar "covered")) (EVar "args"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PTuple" (PVar "args"))) (EApp (EApp (EApp (EVar "deadAmong") (EBinOp ">>" (EVar "PTuple") (EVar "place"))) (EVar "covered")) (EVar "args"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PList" (PVar "args"))) (EApp (EApp (EApp (EVar "deadAmong") (EBinOp ">>" (EVar "PList") (EVar "place"))) (EVar "covered")) (EVar "args"))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (ELam ((PVar "q")) (EApp (EVar "place") (EApp (EApp (EVar "PCons") (EVar "q")) (EVar "t"))))) (EVar "covered")) (EVar "h")) (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (ELam ((PVar "q")) (EApp (EVar "place") (EApp (EApp (EVar "PCons") (EVar "h")) (EVar "q"))))) (EVar "covered")) (EVar "t")))) (clause (PWild (PVar "place") (PVar "covered") (PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "rest"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub")))) (EMatch (EMethodRef "sub") (arm (PCon "Some" (PVar "p")) () (EBlock (DoLet false true (PVar "within") (ELam ((PVar "q")) (EBlock (DoLet false false (PVar "field") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "q")))) (DoExpr (EApp (EVar "place") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EApp (EVar "updateAt") (EVar "i")) (EVar "field")) (EVar "fields"))) (EVar "rest"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (EVar "within")) (EVar "covered")) (EVar "p"))))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "indexed") (EVar "fields")))) (clause ((PVar "nested") (PVar "place") (PVar "covered") (POr (PCon "PLoc" PWild (PVar "p")) (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild))) (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "nested")) (EVar "place")) (EVar "covered")) (EVar "p"))) (clause (PWild PWild PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))) (lgb "deadAmong" (clause ((PVar "place") (PVar "covered") (PVar "args")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "arg"))) (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (ELam ((PVar "q")) (EApp (EVar "place") (EApp (EApp (EApp (EVar "updateAt") (EVar "i")) (EVar "q")) (EVar "args"))))) (EVar "covered")) (EVar "arg")))) (EApp (EVar "indexed") (EVar "args"))))) (lgb "deadFrom" (clause (PWild PWild PWild PWild (PList)) (EListLit)) (clause ((PVar "nested") (PVar "place") (PVar "k") (PVar "covered") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "q") (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "place") (EVar "a")))) (DoLet false false (PVar "covered2") (EIf (EVar "unguarded") (EBinOp "::" (EListLit (EVar "q")) (EVar "covered")) (EVar "covered"))) (DoLet false false (PVar "later") (EApp (EApp (EApp (EApp (EApp (EVar "deadFrom") (EVar "nested")) (EVar "place")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "covered2")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "patUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "covered")) (EVar "q")) (EBinOp "::" (ETuple (EApp (EApp (EVar "DeadAlt") (EVar "nested")) (EVar "k")) (EApp (EVar "patLoc") (EVar "a"))) (EVar "later")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "True")) (EVar "place")) (EVar "covered")) (EVar "a")) (EVar "later")))))))) (EIf (EFieldAccess (EVar "oracle") "scanOr") (EApp (EApp (EApp (EApp (EVar "deadIn") (EVar "False")) (EVar "identity")) (EVar "precMatrix")) (EVar "pat")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "patHasRange" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patHasRange" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patHasRange" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "args")))
(DFunDef false "patHasRange" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EVar "patHasRange") (EVar "h")) (EApp (EVar "patHasRange") (EVar "t"))))
(DFunDef false "patHasRange" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "ps")))
(DFunDef false "patHasRange" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "ps")))
(DFunDef false "patHasRange" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patHasRange") (EVar "p")))
(DFunDef false "patHasRange" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patHasRange")) (EVar "ps")))
(DFunDef false "patHasRange" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "anyList") (EVar "recFieldHasRange")) (EVar "fields")))
(DFunDef false "patHasRange" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patHasRange") (EVar "p")))
(DFunDef false "patHasRange" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild))) (EVar "False"))
(DTypeSig false "recFieldHasRange" (TyFun (TyCon "RecPatField") (TyCon "Bool")))
(DFunDef false "recFieldHasRange" ((PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EVar "False"))
(DFunDef false "recFieldHasRange" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patHasRange") (EVar "p")))
(DTypeSig true "usefulWitness" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))))
(DFunDef false "usefulWitness" ((PVar "oracle") (PVar "col0") (PVar "pmat") (PVar "ncols")) (EMatch (EUnOp "!" (EFieldAccess (EVar "oracle") "search")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EApp (EVar "searchedBranches") (EVar "s"))) (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "ncols"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "oracle") "stepsLeft")) (EApp (EVar "directSteps") (EVar "pmat")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EApp (EVar "countedBranches") (EFieldAccess (EVar "oracle") "stepsLeft"))) (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "ncols"))) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "oracle") "stepsLeft")) (ELit (LInt 0))) (EVar "found") (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EApp (EVar "searchedBranches") (EApp (EVar "startSearch") (EVar "oracle")))) (EVar "oracle")) (EVar "col0")) (EVar "pmat")) (EVar "ncols"))))))))
(DTypeAlias false "Enters" () (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DTypeSig false "countedBranches" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Enters")))
(DFunDef false "countedBranches" ((PVar "steps")) (ELam (PWild PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "steps")) (EBinOp "-" (EUnOp "!" (EVar "steps")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EUnOp "!" (EVar "steps")) (ELit (LInt 0)))))))
(DTypeSig false "searchedBranches" (TyFun (TyCon "Search") (TyCon "Enters")))
(DFunDef false "searchedBranches" ((PVar "s")) (ELam ((PVar "rows") (PVar "ncols")) (EBinOp "&&" (EApp (EApp (EApp (EVar "searchUseful") (EVar "s")) (EVar "rows")) (EApp (EApp (EVar "replicate") (EVar "ncols")) (EVar "PWild"))) (EApp (EVar "not") (EApp (EVar "searchSpent") (EVar "s"))))))
(DTypeSig false "witnessIn" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessIn" (PWild PWild PWild (PList) (PVar "ncols")) (EApp (EVar "Some") (EApp (EApp (EVar "replicate") (EVar "ncols")) (EVar "PWild"))))
(DFunDef false "witnessIn" (PWild PWild PWild (PCons PWild PWild) (PLit (LInt 0))) (EVar "None"))
(DFunDef false "witnessIn" ((PVar "enters") (PVar "oracle") (PVar "col0") (PVar "pmat0") (PVar "ncols")) (EBlock (DoLet false false (PVar "pmat") (EApp (EApp (EVar "expandOrHeads") (EVar "oracle")) (EVar "pmat0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "witnessWild") (EVar "enters")) (EVar "oracle")) (EApp (EApp (EApp (EVar "columnCtors") (EVar "oracle")) (EVar "col0")) (EVar "pmat"))) (EVar "pmat")) (EVar "ncols")))))
(DTypeSig false "witnessWild" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessWild" ((PVar "enters") (PVar "oracle") (PCon "None") (PVar "pmat") (PVar "ncols")) (EApp (EApp (EVar "witnessPrepend") (EVar "PWild")) (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EVar "enters")) (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EBinOp "-" (EVar "ncols") (ELit (LInt 1))))))
(DFunDef false "witnessWild" ((PVar "enters") (PVar "oracle") (PCon "Some" (PVar "ctors")) (PVar "pmat") (PVar "ncols")) (EApp (EApp (EApp (EApp (EApp (EVar "witnessSig") (EVar "enters")) (EVar "oracle")) (EVar "ctors")) (EVar "pmat")) (EVar "ncols")))
(DTypeSig false "witnessSig" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessSig" ((PVar "enters") (PVar "oracle") (PVar "ctors") (PVar "pmat") (PVar "ncols")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EVar "headBuckets") (EVar "pmat")) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EApp (EVar "allCovered") (EVar "ctors")) (EVar "buckets")) (EBlock (DoLet false false (PVar "branchRows") (EIf (EApp (EVar "anyWildHead") (EVar "pmat")) (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "specializeCon") (EVar "c")) (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (EVar "pmat"))) (ELam ((PVar "c")) (EApp (EVar "reverseL") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "buckets"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "firstWitnessBranch") (EVar "enters")) (EVar "oracle")) (EVar "ctors")) (EVar "branchRows")) (EVar "ncols")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EVar "missingCtorPat") (EVar "oracle")) (EVar "ctors")) (EVar "buckets")) (EVar "$sec$s")))) (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EVar "enters")) (EVar "oracle")) (EVar "None")) (EApp (EVar "defaultMatrix") (EVar "pmat"))) (EBinOp "-" (EVar "ncols") (ELit (LInt 1)))))))))
(DTypeSig false "firstWitnessBranch" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "firstWitnessBranch" ((PVar "enters") (PVar "oracle") (PVar "xs0") (PVar "branchRows") (PVar "ncols")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "witnessBranch") (EVar "enters")) (EVar "oracle")) (EVar "c")) (EApp (EVar "branchRows") (EVar "c"))) (EVar "ncols")) (arm (PCon "Some" (PVar "w")) () (EApp (EVar "Some") (EVar "w"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "cs"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "witnessBranch" (TyFun (TyCon "Enters") (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))))))
(DFunDef false "witnessBranch" ((PVar "enters") (PVar "oracle") (PVar "c") (PVar "rows") (PVar "ncols")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (DoLet false false (PVar "width") (EBinOp "-" (EBinOp "+" (EVar "a") (EVar "ncols")) (ELit (LInt 1)))) (DoExpr (EIf (EApp (EApp (EVar "enters") (EVar "rows")) (EVar "width")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ws")) (EBinOp "::" (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "take") (EVar "a")) (EVar "ws"))) (EApp (EApp (EVar "drop") (EVar "a")) (EVar "ws"))))) (EApp (EApp (EApp (EApp (EApp (EVar "witnessIn") (EVar "enters")) (EVar "oracle")) (EVar "None")) (EVar "rows")) (EVar "width"))) (EVar "None")))))
(DTypeSig false "witnessPrepend" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "witnessPrepend" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "witnessPrepend" ((PVar "p") (PCon "Some" (PVar "ws"))) (EApp (EVar "Some") (EBinOp "::" (EVar "p") (EVar "ws"))))
(DTypeSig false "missingCtorPat" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyCon "Pat")))))
(DFunDef false "missingCtorPat" ((PVar "oracle") (PVar "ctors") (PVar "present")) (EMatch (EApp (EApp (EVar "firstMissing") (EVar "ctors")) (EVar "present")) (arm (PCon "None") () (EVar "PWild")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "replicate") (EApp (EApp (EVar "oGetArity") (EVar "oracle")) (EVar "c"))) (EVar "PWild"))))))
(DTypeSig false "firstMissing" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstMissing" ((PList) PWild) (EVar "None"))
(DFunDef false "firstMissing" ((PCons (PVar "c") (PVar "cs")) (PVar "present")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "present")) (EApp (EApp (EVar "firstMissing") (EVar "cs")) (EVar "present")) (EApp (EVar "Some") (EVar "c"))))
(DTypeSig true "renderWitness" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "renderWitness" ((PVar "p")) (EApp (EApp (EVar "renderWit") (EVar "False")) (EVar "p")))
(DTypeSig false "renderWit" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyCon "String"))))
(DFunDef false "renderWit" ((PVar "paren") (PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EApp (EApp (EVar "renderConWit") (EVar "paren")) (EVar "c")) (EVar "args")))
(DFunDef false "renderWit" (PWild PWild) (ELit (LString "_")))
(DTypeSig false "renderConWit" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "String")))))
(DFunDef false "renderConWit" ((PVar "paren") (PVar "c") (PVar "args")) (EIf (EBinOp "==" (EVar "c") (EVar "listNilCtor")) (ELit (LString "[]")) (EIf (EBinOp "==" (EVar "c") (EVar "listConsCtor")) (EApp (EApp (EVar "renderCons") (EVar "paren")) (EVar "args")) (EIf (EBinOp "==" (EVar "c") (EVar "unitCtor")) (ELit (LString "()")) (EMatch (EApp (EVar "tupleArityOfName") (EVar "c")) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderWit") (EVar "False"))) (EVar "args"))))) (ELit (LString ")")))) (arm (PVar "$guard$miss") () (EIf (EApp (EVar "isEmptyArgs") (EVar "args")) (EApp (EVar "identityName") (EVar "c")) (EIf (EVar "otherwise") (EApp (EApp (EVar "parenWrapWit") (EVar "paren")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "identityName") (EVar "c")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderWit") (EVar "True"))) (EVar "args"))))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "renderCons" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "String"))))
(DFunDef false "renderCons" ((PVar "paren") (PCons (PVar "h") (PCons (PVar "t") PWild))) (EApp (EApp (EVar "parenWrapWit") (EVar "paren")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderWit") (EVar "True")) (EVar "h")))) (ELit (LString " :: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderWit") (EVar "False")) (EVar "t")))) (ELit (LString "")))))
(DFunDef false "renderCons" (PWild PWild) (ELit (LString "_ :: _")))
(DTypeSig false "isEmptyArgs" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isEmptyArgs" ((PList)) (EVar "True"))
(DFunDef false "isEmptyArgs" ((PCons PWild PWild)) (EVar "False"))
(DTypeSig false "parenWrapWit" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "parenWrapWit" ((PCon "True") (PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))))
(DFunDef false "parenWrapWit" ((PCon "False") (PVar "s")) (EVar "s"))
(DTypeSig false "isIrrefutablePat" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isIrrefutablePat" ((PVar "oracle") (PVar "p")) (EBinOp "||" (EApp (EVar "plainParameter") (EVar "p")) (EBinOp "&&" (EApp (EApp (EVar "recFieldsKnown") (EVar "oracle")) (EVar "p")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EVar "None")) (EListLit (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EVar "p"))))) (EListLit (EVar "PWild")))))))
(DTypeSig false "boolAlwaysTrue" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "boolAlwaysTrue" ((PVar "bound") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "boolAlwaysTrue") (EVar "bound")) (EVar "e")))
(DFunDef false "boolAlwaysTrue" ((PVar "bound") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "boolAlwaysTrue") (EVar "bound")) (EVar "e")))
(DFunDef false "boolAlwaysTrue" ((PVar "bound") (PCon "EVar" (PLit (LString "otherwise")))) (EApp (EVar "not") (EApp (EVar "bound") (ELit LUnit))))
(DFunDef false "boolAlwaysTrue" (PWild (PCon "EVar" (PLit (LString "True")))) (EVar "True"))
(DFunDef false "boolAlwaysTrue" (PWild (PCon "ELit" (PCon "LBool" (PCon "True")))) (EVar "True"))
(DFunDef false "boolAlwaysTrue" (PWild PWild) (EVar "False"))
(DTypeSig false "guardAlwaysFires" (TyFun (TyCon "Oracle") (TyFun (TyCon "Guard") (TyCon "Bool"))))
(DFunDef false "guardAlwaysFires" ((PVar "oracle") (PCon "GBool" (PVar "e"))) (EApp (EApp (EVar "boolAlwaysTrue") (EFieldAccess (EVar "oracle") "otherwiseBound")) (EVar "e")))
(DFunDef false "guardAlwaysFires" ((PVar "oracle") (PCon "GBind" (PVar "p") PWild)) (EApp (EApp (EVar "isIrrefutablePat") (EVar "oracle")) (EVar "p")))
(DTypeSig false "guardsDecidablyExhaustive" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool"))))
(DFunDef false "guardsDecidablyExhaustive" ((PVar "oracle") (PVar "gs")) (EApp (EApp (EVar "allList") (EApp (EVar "guardAlwaysFires") (EVar "oracle"))) (EVar "gs")))
(DTypeSig false "guardArmsTotal" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Bool"))))
(DFunDef false "guardArmsTotal" ((PVar "oracle") (PVar "arms")) (EApp (EApp (EVar "anyList") (EApp (EVar "guardArmTotal") (EVar "oracle"))) (EVar "arms")))
(DTypeSig false "guardArmTotal" (TyFun (TyCon "Oracle") (TyFun (TyCon "GuardArm") (TyCon "Bool"))))
(DFunDef false "guardArmTotal" ((PVar "oracle") (PCon "GuardArm" (PVar "gs") PWild)) (EApp (EApp (EVar "guardsDecidablyExhaustive") (EVar "oracle")) (EVar "gs")))
(DTypeSig false "clauseGuardsTotal" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "clauseGuardsTotal" ((PVar "oracle") (PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "clauseIsGuardedPartial") (EVar "oracle")) (EVar "c"))))
(DTypeSig false "clauseIsGuardedPartial" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "clauseIsGuardedPartial" ((PVar "oracle") (PTuple PWild (PVar "body"))) (EMatch (EApp (EVar "underWhere") (EVar "body")) (arm (PCon "EGuards" (PVar "arms")) () (EApp (EVar "not") (EApp (EApp (EVar "guardArmsTotal") (EVar "oracle")) (EVar "arms")))) (arm PWild () (EVar "False"))))
(DTypeSig false "underWhere" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "underWhere" ((PCon "ELetGroup" PWild (PVar "body"))) (EApp (EVar "underWhere") (EVar "body")))
(DFunDef false "underWhere" ((PVar "body")) (EVar "body"))
(DTypeSig false "clausePats" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "clausePats" ((PTuple (PVar "pats") PWild)) (EVar "pats"))
(DTypeSig false "guardWarning" (TyCon "String"))
(DFunDef false "guardWarning" () (ELit (LString "Warning: guards may not be exhaustive")))
(DTypeSig false "plainCatchAll" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "plainCatchAll" ((PTuple (PVar "pats") (PVar "body"))) (EMatch (EApp (EVar "underWhere") (EVar "body")) (arm (PCon "EGuards" PWild) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "allList") (EVar "plainParameter")) (EVar "pats")))))
(DTypeSig false "plainParameter" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "plainParameter" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "plainParameter" ((PCon "PWild")) (EVar "True"))
(DFunDef false "plainParameter" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "plainParameter") (EVar "p")))
(DFunDef false "plainParameter" (PWild) (EVar "False"))
(DTypeSig false "checkGroup" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkGroup" (PWild PWild (PList (PVar "clause"))) (EIf (EApp (EVar "plainCatchAll") (EVar "clause")) (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkGroup" ((PVar "oracle0") (PVar "name") (PVar "clauses")) (ELetGroup ((lgb "oracle" (clause () (ERecordUpdate (EVar "oracle0") ((fa "search" (EApp (EVar "Ref") (EVar "None")))))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "clausePats") (EVar "c"))) (EApp (EVar "groupArity") (EVar "clauses"))))) (EVar "clauses")) (EListLit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EApp (EVar "clausePats") (EVar "c"))))) (EVar "clauses")) (EListLit) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EApp (EVar "checkGroupCoverage") (EVar "oracle")) (EVar "name")) (EVar "clauses")) (EApp (EApp (EApp (EVar "unreachableClauses") (EVar "oracle")) (EVar "name")) (EVar "clauses"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "checkGroupCoverage" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkGroupCoverage" ((PVar "oracle") (PVar "name") (PVar "clauses")) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "clauseIsGuardedPartial") (EVar "oracle"))) (EVar "clauses")) (EApp (EApp (EVar "checkGroupCovered") (EVar "oracle")) (EVar "clauses")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "checkGroupClauses") (EVar "oracle")) (EVar "name")) (EVar "clauses")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unreachableClauses" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "unreachableClauses" ((PVar "oracle") (PVar "name") (PVar "clauses")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "prec") (PVar "cols") (PCons (PAs "c" (PTuple (PVar "pats") (PVar "body"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "row") (EApp (EApp (EMethodRef "map") (EApp (EVar "desugarPat") (EVar "oracle"))) (EVar "pats"))) (DoLet false false (PVar "covers") (EBinOp "&&" (EApp (EApp (EVar "clauseGuardsTotal") (EVar "oracle")) (EVar "c")) (EApp (EApp (EVar "allList") (EApp (EVar "coversWhatItMatches") (EVar "oracle"))) (EVar "pats")))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "anyEscapes") (EVar "cols")) (EVar "row")) (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EVar "None")) (EVar "prec")) (EVar "row")))) (EBinOp "::" (ETuple (EVar "WUnreachableClause") (EApp (EVar "unreachableClauseMsg") (EVar "name")) (EApp (EVar "clauseLoc") (ETuple (EVar "pats") (EVar "body")))) (EApp (EApp (EApp (EVar "go") (EVar "prec")) (EVar "cols")) (EVar "rest"))) (EIf (EVar "covers") (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "row") (EVar "prec"))) (EApp (EApp (EApp (EVar "zipWith") (EVar "noteHeads")) (EVar "row")) (EVar "cols"))) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "prec")) (EVar "cols")) (EVar "rest"))))))))) (EIf (EBinOp "==" (EApp (EVar "groupArity") (EVar "clauses")) (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EListLit)) (EApp (EApp (EVar "replicate") (EApp (EVar "groupArity") (EVar "clauses"))) (EVar "noHeadRows"))) (EVar "clauses")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "unreachableClauseMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unreachableClauseMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: unreachable clause of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; earlier clauses already cover it"))))
(DTypeSig false "coversWhatItMatches" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "coversWhatItMatches" ((PVar "oracle") (PVar "p")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "p"))) (EApp (EApp (EVar "recFieldsKnown") (EVar "oracle")) (EVar "p"))))
(DTypeSig false "recFieldsKnown" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "recFieldsKnown" ((PVar "oracle") (PVar "p")) (EApp (EApp (EVar "allList") (EApp (EVar "knownFields") (EVar "oracle"))) (EApp (EVar "patRecCtors") (EVar "p"))))
(DTypeSig false "knownFields" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyCon "TyConOrigin") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "knownFields" ((PVar "oracle") (PTuple (PVar "org") (PVar "c"))) (EApp (EVar "isSome") (EApp (EApp (EVar "oGetCtorFields") (EVar "oracle")) (EApp (EApp (EApp (EVar "patCtorKey") (EVar "oracle")) (EVar "org")) (EVar "c")))))
(DTypeSig false "patRecCtors" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "TyConOrigin") (TyCon "String")))))
(DFunDef false "patRecCtors" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") PWild)) (EBinOp "::" (ETuple (EVar "org") (EVar "c")) (EApp (EApp (EDictApp "flatMap") (EVar "recFieldCtors")) (EVar "fields"))))
(DFunDef false "patRecCtors" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EVar "patRecCtors") (EVar "h")) (EApp (EVar "patRecCtors") (EVar "t"))))
(DFunDef false "patRecCtors" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRecCtors")) (EVar "ps")))
(DFunDef false "patRecCtors" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patRecCtors") (EVar "p")))
(DFunDef false "patRecCtors" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patRecCtors") (EVar "p")))
(DFunDef false "patRecCtors" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))
(DTypeSig false "recFieldCtors" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "TyConOrigin") (TyCon "String")))))
(DFunDef false "recFieldCtors" ((PCon "RecPatField" PWild PWild PWild (PVar "mPat"))) (EMatch (EVar "mPat") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "patRecCtors") (EVar "p"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "checkGroupCovered" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "checkGroupCovered" ((PVar "oracle") (PVar "clauses")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "groupArity") (EVar "clauses"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "clauses"))) (DoLet false false (PVar "query") (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PTuple") (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (EApp (EVar "tupleCtorName") (EVar "arity"))))) (EVar "rows")) (EVar "query")) (EListLit (ETuple (EVar "WGuardInexhaustive") (EVar "guardWarning") (EApp (EVar "groupLoc") (EVar "clauses")))) (EListLit)))))
(DTypeSig false "checkGroupClauses" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkGroupClauses" ((PVar "oracle") (PVar "name") (PVar "clauses")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "groupArity") (EVar "clauses"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "clauses"))) (DoLet false false (PVar "query") (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PTuple") (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (EApp (EVar "tupleCtorName") (EVar "arity"))))) (EVar "rows")) (EVar "query")) (EListLit (ETuple (EVar "WNonexhaustiveClauses") (EApp (EApp (EApp (EApp (EVar "nonExhaustiveClausesMsg") (EVar "oracle")) (EVar "name")) (EVar "arity")) (EVar "rows")) (EApp (EVar "groupLoc") (EVar "clauses")))) (EListLit)))))
(DTypeSig false "nonExhaustiveClausesMsg" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "String"))))))
(DFunDef false "nonExhaustiveClausesMsg" ((PVar "oracle") (PVar "name") (PVar "arity") (PVar "rows")) (EMatch (EApp (EApp (EApp (EApp (EVar "usefulWitness") (EVar "oracle")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "OriginBuiltin")) (EApp (EVar "tupleCtorName") (EVar "arity"))))) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PCons (PVar "w") PWild)) () (EBlock (DoLet false false (PVar "spelled") (EApp (EApp (EVar "respelledWitness") (EVar "oracle")) (EVar "w"))) (DoLet false false (PVar "witnessStr") (EApp (EApp (EVar "renderClauseWitness") (EVar "arity")) (EVar "spelled"))) (DoLet false false (PVar "hint") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add a `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderClauseParams") (EVar "spelled")))) (ELit (LString " = ...` clause")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: non-exhaustive clauses of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: missing `"))) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString "`; "))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: the clauses of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` overlap in too many ways to check that they cover every value; add a clause that takes any argument"))))))
(DTypeSig true "respelledWitness" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "respelledWitness" ((PVar "oracle") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EFieldAccess (EVar "oracle") "keySpelling") (EVar "c"))) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "respelledWitness") (EVar "oracle"))) (EVar "args"))))
(DFunDef false "respelledWitness" (PWild (PVar "p")) (EVar "p"))
(DTypeSig false "renderClauseWitness" (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyCon "String"))))
(DFunDef false "renderClauseWitness" ((PLit (LInt 1)) (PCon "PCon" PWild PWild (PCons (PVar "inner") PWild))) (EApp (EVar "renderWitness") (EVar "inner")))
(DFunDef false "renderClauseWitness" (PWild (PVar "w")) (EApp (EVar "renderWitness") (EVar "w")))
(DTypeSig false "renderClauseParams" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "renderClauseParams" ((PVar "w")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderWit") (EVar "True"))) (EApp (EVar "ctorArgs") (EVar "w")))))
(DTypeSig false "groupLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "groupLoc" ((PList)) (EVar "None"))
(DFunDef false "groupLoc" ((PCons (PTuple PWild (PVar "body")) PWild)) (EApp (EVar "clauseBodyLoc") (EVar "body")))
(DTypeSig false "clauseBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "clauseBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "clauseBodyLoc" ((PCon "EDoOrigin" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "clauseBodyLoc" ((PCon "EGuards" (PVar "arms"))) (EApp (EVar "guardArmsLoc") (EVar "arms")))
(DFunDef false "clauseBodyLoc" (PWild) (EVar "None"))
(DTypeSig false "leftmostLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "leftmostLoc" ((PCon "EBinOp" PWild (PVar "l") PWild PWild)) (EApp (EVar "leftmostLoc") (EVar "l")))
(DFunDef false "leftmostLoc" ((PCon "EInfix" PWild (PVar "l") PWild)) (EApp (EVar "leftmostLoc") (EVar "l")))
(DFunDef false "leftmostLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "leftmostLoc") (EVar "f")))
(DFunDef false "leftmostLoc" ((PVar "e")) (EApp (EVar "clauseBodyLoc") (EVar "e")))
(DTypeSig false "guardArmsLoc" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "guardArmsLoc" ((PList)) (EVar "None"))
(DFunDef false "guardArmsLoc" ((PCons (PCon "GuardArm" (PVar "guards") (PVar "body")) (PVar "rest"))) (EMatch (EApp (EVar "clauseBodyLoc") (EVar "body")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EMatch (EApp (EVar "guardCondsLoc") (EVar "guards")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "guardArmsLoc") (EVar "rest")))))))
(DTypeSig false "guardCondsLoc" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "guardCondsLoc" ((PList)) (EVar "None"))
(DFunDef false "guardCondsLoc" ((PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EMatch (EApp (EVar "clauseBodyLoc") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "guardCondsLoc") (EVar "rest")))))
(DFunDef false "guardCondsLoc" ((PCons (PCon "GBind" PWild (PVar "e")) (PVar "rest"))) (EMatch (EApp (EVar "clauseBodyLoc") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "guardCondsLoc") (EVar "rest")))))
(DTypeSig false "holdsRejectedCtor" (TyFun (TyCon "Oracle") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "||" (EApp (EFieldAccess (EVar "oracle") "rejectedCtor") (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild)) (EBinOp "||" (EApp (EFieldAccess (EVar "oracle") "rejectedCtor") (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "recFieldHoldsRejected") (EVar "oracle"))) (EVar "fields"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "h")) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "t"))))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsRejectedCtor") (EVar "oracle"))) (EVar "ps")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "p")))
(DFunDef false "holdsRejectedCtor" ((PVar "oracle") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "p")))
(DFunDef false "holdsRejectedCtor" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig false "recFieldHoldsRejected" (TyFun (TyCon "Oracle") (TyFun (TyCon "RecPatField") (TyCon "Bool"))))
(DFunDef false "recFieldHoldsRejected" ((PVar "oracle") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "holdsRejectedCtor") (EVar "oracle")) (EVar "p")))
(DFunDef false "recFieldHoldsRejected" (PWild PWild) (EVar "False"))
(DTypeSig false "groupArity" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "Int")))
(DFunDef false "groupArity" ((PList)) (ELit (LInt 0)))
(DFunDef false "groupArity" ((PCons (PVar "c") PWild)) (EApp (EVar "listLen") (EApp (EVar "clausePats") (EVar "c"))))
(DTypeSig false "totalClauseRows" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "totalClauseRows" (PWild (PList)) (EListLit))
(DFunDef false "totalClauseRows" ((PVar "oracle") (PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EApp (EVar "clauseGuardsTotal") (EVar "oracle")) (EVar "c")) (EBinOp "::" (EListLit (EApp (EApp (EVar "desugarPat") (EVar "oracle")) (EApp (EVar "PTuple") (EApp (EVar "clausePats") (EVar "c"))))) (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "totalClauseRows") (EVar "oracle")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "groupByName" ((PVar "items")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EVar "bucketClauses") (EVar "items")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketFor") (EVar "n")) (EVar "buckets")))))) (EApp (EApp (EVar "firstSeenNames") (EVar "items")) (EVar "omEmpty"))))))
(DTypeAlias false "ClauseBuckets" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DTypeSig false "bucketClauses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "ClauseBuckets") (TyCon "ClauseBuckets"))))
(DFunDef false "bucketClauses" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bucketClauses" ((PCons (PTuple (PVar "n") (PVar "c")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bucketClauses") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "c") (EApp (EApp (EVar "bucketFor") (EVar "n")) (EVar "acc")))) (EVar "acc"))))
(DTypeSig false "bucketFor" (TyFun (TyCon "String") (TyFun (TyCon "ClauseBuckets") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "bucketFor" ((PVar "n") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "cs")) () (EVar "cs")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "firstSeenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "firstSeenNames" ((PList) PWild) (EListLit))
(DFunDef false "firstSeenNames" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "firstSeenNames") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "n") (EApp (EApp (EVar "firstSeenNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "letGroupWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "letGroupWarnings" ((PVar "oracle") (PVar "body")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkLetBind") (EVar "oracle"))) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DTypeSig false "checkLetBind" (TyFun (TyCon "Oracle") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "checkLetBind" ((PVar "oracle") (PCon "LetBind" (PVar "name") (PVar "funclauses") (PVar "site") PWild)) (EApp (EApp (EMethodRef "map") (EApp (EVar "locatedAt") (ELam (PWild) (EApp (EVar "Some") (EVar "site"))))) (EApp (EApp (EApp (EVar "checkGroup") (EVar "oracle")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "funClauseToClause")) (EVar "funclauses")))))
(DTypeSig false "funClauseToClause" (TyFun (TyCon "FunClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "funClauseToClause" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "collectLetBinds" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "collectLetBinds" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EVar "binds") (EApp (EApp (EDictApp "flatMap") (EVar "collectLetBindInner")) (EVar "binds"))) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DFunDef false "collectLetBinds" ((PCon "EApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "a")) (EApp (EVar "collectLetBinds") (EVar "b"))))
(DFunDef false "collectLetBinds" ((PCon "ELam" PWild (PVar "b"))) (EApp (EVar "collectLetBinds") (EVar "b")))
(DFunDef false "collectLetBinds" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e1")) (EApp (EVar "collectLetBinds") (EVar "e2"))))
(DFunDef false "collectLetBinds" ((PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EVar "collectArmBinds")) (EVar "arms"))))
(DFunDef false "collectLetBinds" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "c")) (EApp (EVar "collectLetBinds") (EVar "t"))) (EApp (EVar "collectLetBinds") (EVar "el"))))
(DFunDef false "collectLetBinds" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "a")) (EApp (EVar "collectLetBinds") (EVar "b"))))
(DFunDef false "collectLetBinds" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "collectLetBinds") (EVar "a")))
(DFunDef false "collectLetBinds" ((PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "a")) (EApp (EVar "collectLetBinds") (EVar "b"))))
(DFunDef false "collectLetBinds" ((PCon "EFieldAccess" (PVar "e0") PWild PWild)) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignBinds")) (EVar "fs")))
(DFunDef false "collectLetBinds" ((PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignBinds")) (EVar "fs"))))
(DFunDef false "collectLetBinds" ((PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignBinds")) (EVar "fs"))))
(DFunDef false "collectLetBinds" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EVar "collectLetBinds") (EVar "i"))))
(DFunDef false "collectLetBinds" ((PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "lo")) (EApp (EVar "collectLetBinds") (EVar "hi"))))
(DFunDef false "collectLetBinds" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "lo")) (EApp (EVar "collectLetBinds") (EVar "hi"))))
(DFunDef false "collectLetBinds" ((PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectLetBinds") (EVar "e0")) (EApp (EVar "collectLetBinds") (EVar "lo"))) (EApp (EVar "collectLetBinds") (EVar "hi"))))
(DFunDef false "collectLetBinds" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "doStmtBinds")) (EVar "stmts")))
(DFunDef false "collectLetBinds" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "doStmtBinds")) (EVar "stmts")))
(DFunDef false "collectLetBinds" ((PCon "EAnnot" (PVar "e0") PWild)) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EVar "interpBinds")) (EVar "parts")))
(DFunDef false "collectLetBinds" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EVar "guardArmBinds")) (EVar "arms")))
(DFunDef false "collectLetBinds" ((PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild))) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild))) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "collectLetBinds" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "collectLetBinds" ((PCon "EHeadAnnot" (PVar "e0") PWild)) (EApp (EVar "collectLetBinds") (EVar "e0")))
(DFunDef false "collectLetBinds" ((PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "kv")) (EBinOp "++" (EApp (EVar "collectLetBinds") (EApp (EVar "fst") (EVar "kv"))) (EApp (EVar "collectLetBinds") (EApp (EVar "snd") (EVar "kv")))))) (EVar "kvs")))
(DFunDef false "collectLetBinds" ((PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectLetBinds")) (EVar "es")))
(DFunDef false "collectLetBinds" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "collectLetBindInner" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "collectLetBindInner" ((PCon "LetBind" PWild (PVar "funclauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "funClauseBinds")) (EVar "funclauses")))
(DTypeSig false "funClauseBinds" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "funClauseBinds" ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "collectLetBinds") (EVar "body")))
(DTypeSig false "collectArmBinds" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "collectArmBinds" ((PCon "Arm" PWild (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBinds")) (EVar "gs")) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DTypeSig false "guardBinds" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "guardBinds" ((PCon "GBool" (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "guardBinds" ((PCon "GBind" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig false "guardArmBinds" (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "guardArmBinds" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBinds")) (EVar "gs")) (EApp (EVar "collectLetBinds") (EVar "body"))))
(DTypeSig false "fieldAssignBinds" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "fieldAssignBinds" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig false "doStmtBinds" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "doStmtBinds" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "doStmtBinds" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "doStmtBinds" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "collectLetBinds") (EVar "e")))
(DFunDef false "doStmtBinds" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig false "interpBinds" (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "interpBinds" ((PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "interpBinds" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "collectLetBinds") (EVar "e")))
(DTypeSig true "checkGuardExhaustivenessWith" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "checkGuardExhaustivenessWith" ((PVar "bound") (PVar "rejected") (PVar "oracleDecls") (PVar "checkDecls")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "exhaust.guards")))) (DoLet false false (PVar "decls") (EBinOp "++" (EVar "checkDecls") (EVar "oracleDecls"))) (DoLet false false (PVar "oracle") (ERecordUpdate (EApp (EApp (EVar "withSpellings") (EVar "decls")) (EApp (EVar "buildOracle") (EApp (EApp (EMethodRef "map") (EVar "keyedByName")) (EVar "decls")))) ((fa "otherwiseBound" (EVar "bound")) (fa "rejectedCtor" (EVar "rejected"))))) (DoLet false false (PVar "split") (EApp (EVar "splitNames") (EApp (EApp (EDictApp "flatMap") (EVar "declRunName")) (EVar "checkDecls")))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "clauses"))) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "checkGroup") (EVar "oracle")) (EVar "name")) (EVar "clauses")) (EApp (EApp (EVar "inOneRun") (EVar "split")) (EVar "name"))) (EApp (EMethodRef "map") (EApp (EVar "locatedAt") (ELam (PWild) (EApp (EApp (EVar "topBindingSite") (EVar "name")) (EVar "checkDecls")))))))) (EApp (EVar "groupByName") (EApp (EVar "topFunDefClauses") (EVar "checkDecls")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declBodyWarnings") (EVar "oracle"))) (EVar "checkDecls"))))))
(DTypeSig false "splitNames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "splitNames" ((PVar "runs")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "split") (PList)) (EVar "split")) (clause (PWild (PVar "seen") (PVar "split") (PCons (PCon "None") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (EVar "seen")) (EVar "split")) (EVar "rest"))) (clause ((PVar "prev") (PVar "seen") (PVar "split") (PCons (PCon "Some" (PVar "n")) (PVar "rest"))) (EBlock (DoLet false false (PVar "again") (EBinOp "&&" (EBinOp "/=" (EVar "prev") (EApp (EVar "Some") (EVar "n"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "n"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EIf (EVar "again") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "split")) (EVar "split"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (EVar "omEmpty")) (EVar "omEmpty")) (EVar "runs"))))
(DTypeSig false "declRunName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "declRunName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EVar "Some") (EVar "n"))))
(DFunDef false "declRunName" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))) (EVar "binds")))
(DFunDef false "declRunName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declRunName") (EVar "d")))
(DFunDef false "declRunName" (PWild) (EListLit (EVar "None")))
(DTypeSig false "inOneRun" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "inOneRun" ((PVar "split") (PVar "name") (PVar "warnings")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "split")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "code") PWild PWild)) (EBinOp "/=" (EVar "code") (EVar "WUnreachableClause")))) (EVar "warnings")) (EIf (EVar "otherwise") (EVar "warnings") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Oracle") (TyCon "Oracle"))))
(DFunDef false "withSpellings" ((PVar "decls") (PVar "oracle")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EDictApp "flatMap") (EVar "declSpellings")) (EApp (EApp (EMethodRef "filter") (EVar "hasConstructors")) (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EVar "decls"))))) (DoLet false false (PVar "keys") (EApp (EVar "oracleMap") (EVar "pairs"))) (DoLet false false (PVar "denoting") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "s") (PVar "k"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "s")) (EVar "keys")) (EApp (EVar "Some") (EVar "k"))))) (EVar "pairs"))) (DoLet false false (PVar "spellings") (EApp (EVar "oracleMap") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "s") (PVar "k"))) (ETuple (EVar "k") (EVar "s")))) (EVar "denoting")))) (DoExpr (ERecordUpdate (EVar "oracle") ((fa "spelledKeys" (EVar "keys")) (fa "keySpelling" (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "spellings"))))))))))
(DTypeSig false "declSpellings" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declSpellings" ((PRec "DData" ((rf "dataOrigin" None) (rf "dataCtors" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EApp (EVar "variantName") (EVar "v")) (EApp (EApp (EVar "ctorKey") (EVar "dataOrigin")) (EApp (EVar "declaredCtorName") (EApp (EVar "variantName") (EVar "v"))))))) (EVar "dataCtors")))
(DFunDef false "declSpellings" ((PRec "DNewtype" ((rf "newtypeOrigin" None) (rf "newtypeCtor" None)) true)) (EListLit (ETuple (EVar "newtypeCtor") (EApp (EApp (EVar "ctorKey") (EVar "newtypeOrigin")) (EApp (EVar "declaredCtorName") (EVar "newtypeCtor"))))))
(DFunDef false "declSpellings" (PWild) (EListLit))
(DTypeSig false "declaredCtorName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "declaredCtorName" ((PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EVar "last") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "c")))))
(DTypeSig false "keyedByName" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "keyedByName" ((PAs "d" (PRec "DData" ((rf "dataCtors" None)) true))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EApp (EApp (EMethodRef "map") (ELam ((PCon "Variant" (PVar "n") (PVar "p"))) (EApp (EApp (EVar "Variant") (EApp (EVar "declaredCtorName") (EVar "n"))) (EVar "p")))) (EVar "dataCtors"))))))
(DFunDef false "keyedByName" ((PAs "d" (PRec "DNewtype" ((rf "newtypeCtor" None)) true))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeCtor" (EApp (EVar "declaredCtorName") (EVar "newtypeCtor"))))))
(DFunDef false "keyedByName" ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "keyedByName") (EVar "d"))))
(DFunDef false "keyedByName" ((PVar "d")) (EVar "d"))
(DTypeSig false "checkNamedGroup" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "checkNamedGroup" ((PVar "oracle") (PTuple (PVar "name") (PVar "clauses"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "locatedAt") (ELam (PWild) (EApp (EApp (EVar "findMap") (EVar "clauseLoc")) (EVar "clauses"))))) (EApp (EApp (EApp (EVar "checkGroup") (EVar "oracle")) (EVar "name")) (EVar "clauses"))))
(DTypeSig false "clauseLoc" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "clauseLoc" ((PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EVar "pats"))) (EApp (EVar "leftmostLoc") (EApp (EVar "underWhere") (EVar "body")))))
(DTypeSig true "checkGuardExhaustiveness" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "checkGuardExhaustiveness" ((PVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "warningMessage")) (EApp (EApp (EApp (EApp (EVar "checkGuardExhaustivenessWith") (EVar "otherwiseUnbound")) (ELam (PWild) (EVar "False"))) (EVar "prog")) (EVar "prog"))))
(DTypeSig false "warningMessage" (TyFun (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "String")))
(DFunDef false "warningMessage" ((PTuple PWild (PVar "msg") PWild)) (EVar "msg"))
(DTypeSig true "topFunDefClauses" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "topFunDefClauses" ((PList)) (EListLit))
(DFunDef false "topFunDefClauses" ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") PWild PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EApp (EVar "topFunDefClauses") (EVar "rest"))))
(DFunDef false "topFunDefClauses" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "letBindClauses")) (EVar "binds")) (EApp (EVar "topFunDefClauses") (EVar "rest"))))
(DFunDef false "topFunDefClauses" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "topFunDefClauses") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "topFunDefClauses" ((PCons PWild (PVar "rest"))) (EApp (EVar "topFunDefClauses") (EVar "rest")))
(DTypeSig false "letBindClauses" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "letBindClauses" ((PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "n") (EApp (EVar "funClauseToClause") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "topBindingSite" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "topBindingSite" ((PVar "name") (PVar "decls")) (EApp (EApp (EVar "findMap") (EBinOp "<<" (EApp (EVar "bindingSite") (EVar "name")) (EVar "bareDecl"))) (EVar "decls")))
(DTypeSig false "bindingSite" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "bindingSite" ((PVar "name") (PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "site") PWild)) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "bindingSite" ((PVar "name") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "LetBind" PWild PWild (PVar "site") PWild)) (EVar "site"))) (EApp (EApp (EDictApp "find") (ELam ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EBinOp "==" (EVar "n") (EVar "name")))) (EVar "binds"))))
(DFunDef false "bindingSite" (PWild PWild) (EVar "None"))
(DTypeSig false "locatedAt" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "locatedAt" ((PVar "site") (PTuple (PVar "code") (PVar "msg") (PCon "None"))) (ETuple (EVar "code") (EVar "msg") (EApp (EVar "site") (ELit LUnit))))
(DFunDef false "locatedAt" (PWild (PVar "warning")) (EVar "warning"))
(DTypeSig false "declBodyWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkLetBind") (EVar "oracle"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectLetBindInner")) (EVar "binds"))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PRec "DImpl" ((rf "methods" None)) true)) (EBlock (DoLet false false (PVar "clauses") (EApp (EVar "implClauses") (EVar "methods"))) (DoLet false false (PVar "split") (EApp (EVar "splitNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "c"))))) (EVar "clauses")))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "cs"))) (EBinOp "|>" (EApp (EApp (EVar "checkNamedGroup") (EVar "oracle")) (ETuple (EVar "name") (EVar "cs"))) (EApp (EApp (EVar "inOneRun") (EVar "split")) (EVar "name"))))) (EApp (EVar "groupByName") (EVar "clauses"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "implMethodBodyWarnings") (EVar "oracle"))) (EVar "methods"))))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PRec "DInterface" ((rf "methods" None)) true)) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkNamedGroup") (EVar "oracle"))) (EApp (EVar "groupByName") (EApp (EVar "ifaceDefaultClauses") (EVar "methods")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ifaceMethodWarnings") (EVar "oracle"))) (EVar "methods"))))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DFunDef false "declBodyWarnings" ((PVar "oracle") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declBodyWarnings") (EVar "oracle")) (EVar "d")))
(DFunDef false "declBodyWarnings" (PWild PWild) (EListLit))
(DTypeSig false "implClauses" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "implClauses" ((PList)) (EListLit))
(DFunDef false "implClauses" ((PCons (PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EApp (EVar "implClauses") (EVar "rest"))))
(DTypeSig false "ifaceDefaultClauses" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "ifaceDefaultClauses" ((PList)) (EListLit))
(DFunDef false "ifaceDefaultClauses" ((PCons (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "n") (EApp (EVar "funClauseToClause") (EVar "c"))))) (EVar "clauses")) (EApp (EVar "ifaceDefaultClauses") (EVar "rest"))))
(DFunDef false "ifaceDefaultClauses" ((PCons PWild (PVar "rest"))) (EApp (EVar "ifaceDefaultClauses") (EVar "rest")))
(DTypeSig false "implMethodBodyWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "implMethodBodyWarnings" ((PVar "oracle") (PCon "ImplMethod" PWild PWild (PVar "body"))) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EVar "body")))
(DTypeSig false "ifaceMethodWarnings" (TyFun (TyCon "Oracle") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "ifaceMethodWarnings" (PWild (PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "ifaceMethodWarnings" ((PVar "oracle") (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "letGroupWarnings") (EVar "oracle")) (EApp (EVar "snd") (EApp (EVar "funClauseToClause") (EVar "c")))))) (EVar "clauses")))
(DTypeSig true "exhaustToLinesWith" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "exhaustToLinesWith" ((PVar "bound") (PVar "oracleDecls") (PVar "checkDecls")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "warningMessage")) (EApp (EApp (EApp (EApp (EVar "checkGuardExhaustivenessWith") (EVar "bound")) (ELam (PWild) (EVar "False"))) (EVar "oracleDecls")) (EVar "checkDecls")))))
(DTypeSig true "exhaustToLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "exhaustToLines" ((PVar "prog")) (EApp (EApp (EApp (EVar "exhaustToLinesWith") (EVar "otherwiseUnbound")) (EVar "prog")) (EVar "prog")))
