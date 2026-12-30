# META
source_lines=392
stages=DESUGAR,MARK
# SOURCE
-- Constructors as the emitter reads them: owner type, ordinal, arity and cell tag,
-- and how the constructors of one type are told apart (`DiscRep`).

import backend.llvm_emit_state.{gapU, Emit, identityOf, Roster(..)}
import backend.llvm_emit_types.{DiscRep(..)}
import backend.runtime_layout.{ctorTagShift, reservedTypeBase}
import frontend.runtime_constructors.{
  RuntimeOwner(..), namedRuntimeCtor, runtimeCtorFact, runtimeRoster,
  runtimeCtorName, runtimeOwnerWord
}
import ir.constructor_facts.{
  declaredCtorArity, declaredCtorOwner, declaredCtorOrdinal
}
import ir.core_ir.{CExpr(..), CTBranch(..), CHead(..)}
import support.ordmap.{
  OrdMap, omInsert, omLookup, omHasKey, omFromNames, omEmpty
}
import support.symbol_encoding.{hashName}
import support.util.{
  listLen, contains, filterList, allList, anyList, isNonEmptyL
}

-- The declared field type-head names of a constructor (`Rect Float Float` gives
-- ["Float", "Float"]), or [] if unknown.  A field access is not a binder, so no
-- stamp types it; float arithmetic on one reads this (`isFloatFieldOrdinal`).
export
ctorFieldTypeNamesOf : Emit -> String -> List String
ctorFieldTypeNamesOf e con = match omLookup con e.input.ctorFieldIndex
  Some names => names
  None => []

export
isCtor : Emit -> String -> Bool
isCtor e name = isSome (declaredCtorArity e.constructorFacts name)

export
ctorTypeOf : Emit -> String -> Option String
ctorTypeOf e name = declaredCtorOwner e.constructorFacts name

export
ctorsOfType : Emit -> String -> List String
ctorsOfType e ty = match omLookup ty e.constructorFacts.rosters
  Some cs => cs
  None => runtimeCtorsOfType ty

runtimeCtorsOfType : String -> List String
runtimeCtorsOfType ty =
  flatMap
    (owner =>
      if runtimeOwnerWord owner == Some ty then
        filterMap runtimeCtorName (runtimeRoster owner)
      else
        [])
    [RuntimeList, RuntimeOption, RuntimeResult, RuntimeOrdering]

-- the declared arity of constructor `name` (its field count, from the ctor table).
export
ctorArity : Emit -> String -> Int
ctorArity e name = optionOr 0 (declaredCtorArity e.constructorFacts name)

-- The tag of a constructor of List, Option, Result or Ordering, whose type ids are
-- fixed and above any a program's own types get, so that the C runtime can build
-- those cells (`MDK_TAG_*` in runtime/medaka_abi.h) and a program without the
-- prelude can use them.  Resolve refuses a second constructor of one of these names
-- in a program that has the prelude ("Duplicate constructor").
--
-- The reserved type ids: 0 List, 1 Option, 2 Result, 3 Ordering, 4 ByteBlock, 5 the
-- U64 cell (`u64CellTag`), 6 the I64 cell (`i64CellTag`).  The last three name no
-- constructor, so `reservedTag` has no case for them: a user constructor may be
-- spelled `ByteBlock`, and must not get its header.  runtime/medaka_rt.c builds that
-- cell and pins its header to `MDK_TAG(4, 0)`.

reservedTag : String -> Option Int
reservedTag name = do
  id <- namedRuntimeCtor name
  let fact = runtimeCtorFact id
  let slot = match fact.owner
    RuntimeList => Some 0
    RuntimeOption => Some 1
    RuntimeResult => Some 2
    RuntimeOrdering => Some 3
    _ => None
  map (n => (reservedTypeBase + n) * ctorTagShift + fact.ordinal) slot

-- the cell-header tag a NAME stamps / is tested against.  Sentinel headers
-- ("$tuple"/"$ref"/"$closure") keep their hash; the runtime ADTs route through
-- `reservedTag` (fixed, program-stable); every other constructor gets the composite
-- (typeId, ordinal).  Alloc and every tag test route through THIS one function, so
-- the stored tag and the compared tag are identical by construction.
-- Bool immediates are hardcoded by emitVar/emitLit: True→word 3 (ashr1→tag 1),
-- False→word 1 (ashr1→tag 0).  Special-case before the ctor-table lookup so
-- construction and discrimination agree regardless of whether Bool is in the table.
export
cellTag : Emit -> String -> Int
cellTag e name =
  if name == "True" then
    1
  else if name == "False" then
    0
  else if contains name ["$tuple", "$ref", "$closure"] then
    hashName name
  else match reservedTag name
    Some t => t
    None => ctorTypeId e name * ctorTagShift + ctorOrdinal e name

ctorOrdinal : Emit -> String -> Int
ctorOrdinal e name = match declaredCtorOrdinal e.constructorFacts name
  Some ordinal => ordinal
  None =>
    optionOr
      0
      (map (id => (runtimeCtorFact id).ordinal) (namedRuntimeCtor name))

ctorTypeId : Emit -> String -> Int
ctorTypeId e name = match ctorTypeOf e name
  Some ty => match omLookup ty (identityOf e).types
    Some id => id
    None => panic ("llvm: missing type identity " ++ ty)
  None => panic ("llvm: missing constructor owner " ++ name)

export
isOptionCtor : String -> Bool
isOptionCtor name = name == "Some" || name == "None"

-- `isOptionCtor` reads a name, so the names must mean `Option`.  Resolve reserves
-- both in every program that has the prelude.  An emission without it can be
-- handed a type that takes one for another shape, and such a program has no
-- lowering.
export
requireOptionNames : Emit -> Unit
requireOptionNames e =
  if all (optionNameHeld e) ["Some", "None"] then
    ()
  else
    gapU
      e
      "a type other than `Option` declares the constructor `Some` or `None`"

-- whether [name] is undeclared, or declared with the roster and arity of `Option`
optionNameHeld : Emit -> String -> Bool
optionNameHeld e name =
  not (isCtor e name)
    || isSome (unambiguousRoster e name) && isSome (ctorArityOf e name)

-- the name + arity a constructor-LIKE head tests against: a named ADT constructor
-- carries them directly; built-in list HCons/HNil and tuples HTuple reuse the same
-- boxed-cell discipline with the fixed names the alloc sites stamp (emitTuple uses
-- "$tuple"; a user `data … = Cons … | Nil` stamps "Cons"/"Nil").  HLit/HUnit are
-- not constructor-like (HLit goes through emitLitChain; HUnit handled irrefutably
-- before this call — see emitSwitch).
export
conHeadInfo : CHead -> Option (String, Int)
conHeadInfo (HCon c a) = Some (c, a)
conHeadInfo HCons = Some ("Cons", 2)
conHeadInfo HNil = Some ("Nil", 0)
conHeadInfo (HTuple n) = Some ("$tuple", n)
conHeadInfo _ = None

-- The constructor roster of a BUILT-IN ADT absent from the ctor->type table
-- (`ctorTypeOf`/`ctorsOfType` have nothing for these four either — see
-- `reservedTag`, whose grouping this mirrors), keyed by one of its own
-- constructor names since a covered-constructor set only ever carries names
-- (`conHeadInfo`), never a type.
reservedRosterOf : String -> Option (List String)
reservedRosterOf name = do
  id <- namedRuntimeCtor name
  match (runtimeCtorFact id).owner
    RuntimeBool => None
    owner => Some (filterMap runtimeCtorName (runtimeRoster owner))

-- #2848 (S-dead-tails): true when `covered` (the constructor names a
-- CTSwitch's own branches test) already accounts for every constructor of
-- the type owning them, so that switch's own default arm — a CTFail lowering
-- to the `@mdk_nonexhaustive_match` abort — is provably unreachable.
-- The roster MUST come from `resolveRoster`: a lookup that answers
-- `reservedRosterOf` first would test a user type reusing a reserved spelling
-- (`data Doc = Nil | Cons Int Int | Text Int`) against the LIST roster and read
-- `["Cons","Nil"]` as fully covered.  Trying every covered name also makes the
-- answer order-independent.
-- A wrong answer here is bounded: the default arm this proves unreachable is
-- emitted anyway, as the same defined abort `emitTree` emits (`emitConChain`),
-- so a mis-derived roster costs a reached abort, never a silent wrong value.
export
switchIsExhaustive : Emit -> List String -> Bool
switchIsExhaustive _ [] = False
switchIsExhaustive e covered = match resolveRoster e covered
  Some roster =>
    isNonEmptyL roster.roNames
      && coveredBy (omFromNames covered omEmpty) roster.roNames
  None => False

-- The constructor names a CTSwitch's own branches test, in branch order — the
-- covered set `switchIsExhaustive` compares against a type's full roster.
export
coveredCtorNames : List CTBranch -> List String
coveredCtorNames [] = []
coveredCtorNames ((CTBranch h _) :: rest) = match conHeadInfo h
  Some (c, _) => c :: coveredCtorNames rest
  None => coveredCtorNames rest

-- the declared arity of a reserved built-in constructor — the ones Core has
-- no entry for (List/Option/Result/Ordering, mirroring `reservedTag`'s roster).
-- `ctorArity` cannot answer for these: it returns 0 for any absent name, which is
-- indistinguishable from a genuinely nullary ctor and would classify `Cons` as an
-- immediate.  So membership is asked FIRST and this table answers second.
reservedCtorArity : String -> Option Int
reservedCtorArity name = do
  id <- namedRuntimeCtor name
  match (runtimeCtorFact id).owner
    RuntimeBool => None
    _ => Some (runtimeCtorFact id).arity

-- the field count of a constructor when it can be established, `None` when it
-- cannot.  A name BOTH tables claim (a user type declaring one of the exempt
-- reserved spellings) counts as unestablished unless they agree, since the two
-- tables would then describe different values under one tag.
ctorArityOf : Emit -> String -> Option Int
ctorArityOf e name = match reservedCtorArity name
  Some r =>
    if isCtor e name then
      if ctorArity e name == r then Some r else None
    else
      Some r
  None => if isCtor e name then Some (ctorArity e name) else None

-- the representation of ONE constructor: nullary ⇒ immediate word, otherwise a
-- boxed cell.  An unestablished arity is claimed by NEITHER predicate, which
-- lands its type in RepMixed.
ctorIsImmediate : Emit -> String -> Bool
ctorIsImmediate e name = match ctorArityOf e name
  Some a => a == 0
  None => False

ctorIsBoxed : Emit -> String -> Bool
ctorIsBoxed e name = match ctorArityOf e name
  Some a => a > 0
  None => False

-- classify a type from its FULL constructor roster (never a covered subset — a
-- branch list that omits a ctor still has to lower a value of that ctor safely).
ctorRepOfRoster : Emit -> List String -> DiscRep
ctorRepOfRoster e roster =
  let n = listLen roster
  let imms = filterList (ctorIsImmediate e) roster
  let ni = listLen imms
  let nb = listLen (filterList (ctorIsBoxed e) roster)
  if n == 0 || ni + nb < n then
    RepMixed
  else if nb == 0 then
    RepAllImm
  else if ni == 0 then
    RepAllBox
  else if n == 2 then match imms
    [c] => RepTwoSplit c
    _ => RepMixed
  else
    RepMixed

rosterOf : Emit -> List String -> Roster
rosterOf e names =
  Roster names (omFromNames names omEmpty) (ctorRepOfRoster e names)

-- true when `roster` holds every one of `names`.
coveredBy : OrdMap Unit -> List String -> Bool
coveredBy roster names = allList (c => omHasKey c roster) names

-- two ctor-name lists denote the same roster (order is not significant).
sameRoster : List String -> Roster -> Bool
sameRoster a b = listLen a == listLen b.roNames && coveredBy b.roSet a

-- The roster of a declared type, when it has constructors and every one of them
-- is its own.  A switch asks for one constructor at a time (a derived comparison
-- has a switch per constructor), so the answer is kept.
typeRoster : Emit -> String -> Option Roster
typeRoster e ty = match omLookup ty !e.typeRosters
  Some known => known
  None =>
    let names = ctorsOfType e ty
    let found =
      if isNonEmptyL names && rosterOwnedBy e ty names then
        Some (rosterOf e names)
      else
        None
    e.typeRosters := omInsert ty found !e.typeRosters
    found

-- every constructor in `roster` resolves back to type `ty`.  False means some
-- OTHER type also declares one of these names, and `ctorTypeOf` keeps only the
-- first such type — so this roster is not provably the one a scrutinee has.
rosterOwnedBy : Emit -> String -> List String -> Bool
rosterOwnedBy e ty roster =
  not
    (anyList
      (r => match ctorTypeOf e r
        Some t => t /= ty
        None => True)
      roster)

-- The roster a ctor NAME determines, or `None` when the name does not determine
-- exactly one.  Asking `reservedRosterOf` FIRST is the wrong lookup for either
-- the REPRESENTATION or the EXHAUSTIVENESS question, because a driver that
-- does not mangle (`compiler/entries/llvm_emit_main.mdk`) hands over a user type's own
-- `Nil` under the bare name, and reading it as the list `Nil` would make every
-- immediate of that type answer a low-bit test for `Nil`.  So: a name
-- the ctor table knows is resolved through the table, and a name BOTH tables
-- claim must have them agree.
unambiguousRoster : Emit -> String -> Option Roster
unambiguousRoster e name =
  if isCtor e name then do
    ty <- ctorTypeOf e name
    t <- typeRoster e ty
    match reservedRosterOf name
      None => Some t
      Some r => if sameRoster r t then Some t else None
  else
    map (rosterOf e) (reservedRosterOf name)

-- The roster of the type a constructor test is testing, taken from the first
-- covered ctor name that determines one.  Trying every covered name (not just
-- the head) is what keeps a `Nil`-first list switch on the fast path: `Nil` is
-- ambiguous, `Cons` is not, and either one identifies the same type.
resolveRoster : Emit -> List String -> Option Roster
resolveRoster _ [] = None
resolveRoster e (c :: rest) = match unambiguousRoster e c
  Some r => Some r
  None => resolveRoster e rest

-- classify the scrutinee of a constructor test from one head constructor `name`
-- (arity `a`) plus the full set of ctor names the test's own branches cover.
-- The covered set is a SOUNDNESS guard, not an optimisation: the roster is looked
-- up from ONE name, so a branch naming a ctor outside that roster would mean the
-- roster does not describe the scrutinee and no case may be claimed.
export
discRepOfHead : Emit -> String -> Int -> List String -> DiscRep
discRepOfHead e name _ covered
  | any isOptionCtor (name :: covered) =
    if all isOptionCtor (name :: covered) then RepOption else mixedOptionTest e
discRepOfHead e name a covered = match resolveRoster e covered
  Some roster =>
    if coveredBy roster.roSet covered then roster.roRep else RepMixed
  -- No roster: two constructor sets live entirely outside the ctor table, and
  -- both are decided by facts `cellTag`/`emitCtorAlloc` already hardcode.
  -- `$tuple` allocates a cell for every non-empty tuple ⇒ boxed; an EMPTY tuple
  -- would be an immediate, so guard it rather than assume `HUnit` caught it.
  -- `True`/`False` are the hardcoded immediate words 3 and 1.
  None =>
    if name == "$tuple" && a >= 1 && allList (== "$tuple") covered then
      RepAllBox
    else if contains name ["True", "False"]
      && allList (c => c == "True" || c == "False") covered then
      RepAllImm
    else
      RepMixed

-- No test tells a `Some` from a value of another type, so a chain naming both
-- has no lowering.
mixedOptionTest : Emit -> DiscRep
mixedOptionTest e =
  gapU
    e
    "a constructor test covers `Some` or `None` beside another type's constructor"
  RepOption

-- classify the scrutinee of a whole CTSwitch from its branch list.
export
switchDiscRep : Emit -> List CTBranch -> DiscRep
switchDiscRep _ [] = RepMixed
switchDiscRep e (branches@((CTBranch h _) :: _)) = match conHeadInfo h
  Some (c, a) => discRepOfHead e c a (coveredCtorNames branches)
  None => RepMixed

-- a readable tag for the unsupported-node panic (only the nodes a slice-1
-- fixture could hit if it strayed out of scope).
export
ctag : CExpr -> String
ctag (CApp _ _ _) = "CApp (function application)"
ctag (CLam _ _) = "CLam (lambda)"
ctag (CMatch _ _) = "CMatch"
ctag (CDecision _ _ _) = "CDecision (match)"
ctag (CTuple _) = "CTuple"
ctag (CList _) = "CList"
ctag (CArray _) = "CArray"
ctag (CRecord _ _) = "CRecord"
ctag (CFieldAccess _ _ _ _) = "CFieldAccess"
ctag (CRecordUpdate _ _ _) = "CRecordUpdate"
ctag (CRangeList _ _ _) = "CRangeList"
ctag (CRangeArray _ _ _) = "CRangeArray"
ctag (CMethod _ _) = "CMethod (typeclass dispatch)"
ctag (CDict _ _) = "CDict (dictionary)"
ctag (CStatic _) = "CStatic"
ctag (CVariantUpdate _ _ _) = "CVariantUpdate (named-field variant update)"
ctag _ = "?"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "Emit" false) (mem "identityOf" false) (mem "Roster" true))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "DiscRep" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "ctorTagShift" false) (mem "reservedTypeBase" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false) (mem "runtimeRoster" false) (mem "runtimeCtorName" false) (mem "runtimeOwnerWord" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "declaredCtorOwner" false) (mem "declaredCtorOrdinal" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CTBranch" true) (mem "CHead" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "contains" false) (mem "filterList" false) (mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false))))
(DTypeSig true "ctorFieldTypeNamesOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorFieldTypeNamesOf" ((PVar "e") (PVar "con")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "con")) (EFieldAccess (EFieldAccess (EVar "e") "input") "ctorFieldIndex")) (arm (PCon "Some" (PVar "names")) () (EVar "names")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "isCtor" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCtor" ((PVar "e") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name"))))
(DTypeSig true "ctorTypeOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ctorTypeOf" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name")))
(DTypeSig true "ctorsOfType" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsOfType" ((PVar "e") (PVar "ty")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "e") "constructorFacts") "rosters")) (arm (PCon "Some" (PVar "cs")) () (EVar "cs")) (arm (PCon "None") () (EApp (EVar "runtimeCtorsOfType") (EVar "ty")))))
(DTypeSig false "runtimeCtorsOfType" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runtimeCtorsOfType" ((PVar "ty")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "owner")) (EIf (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EVar "owner")) (EApp (EVar "Some") (EVar "ty"))) (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "owner"))) (EListLit)))) (EListLit (EVar "RuntimeList") (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering"))))
(DTypeSig true "ctorArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorArity" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name"))))
(DTypeSig false "reservedTag" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "reservedTag" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (ELet false (PVar "fact") (EApp (EVar "runtimeCtorFact") (EVar "id")) (ELet false (PVar "slot") (EMatch (EFieldAccess (EVar "fact") "owner") (arm (PCon "RuntimeList") () (EApp (EVar "Some") (ELit (LInt 0)))) (arm (PCon "RuntimeOption") () (EApp (EVar "Some") (ELit (LInt 1)))) (arm (PCon "RuntimeResult") () (EApp (EVar "Some") (ELit (LInt 2)))) (arm (PCon "RuntimeOrdering") () (EApp (EVar "Some") (ELit (LInt 3)))) (arm PWild () (EVar "None"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "+" (EBinOp "*" (EBinOp "+" (EVar "reservedTypeBase") (EVar "n")) (EVar "ctorTagShift")) (EFieldAccess (EVar "fact") "ordinal")))) (EVar "slot")))))))
(DTypeSig true "cellTag" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "cellTag" ((PVar "e") (PVar "name")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "True"))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "name") (ELit (LString "False"))) (ELit (LInt 0)) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EListLit (ELit (LString "$tuple")) (ELit (LString "$ref")) (ELit (LString "$closure")))) (EApp (EVar "hashName") (EVar "name")) (EMatch (EApp (EVar "reservedTag") (EVar "name")) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "ctorTypeId") (EVar "e")) (EVar "name")) (EVar "ctorTagShift")) (EApp (EApp (EVar "ctorOrdinal") (EVar "e")) (EVar "name")))))))))
(DTypeSig false "ctorOrdinal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorOrdinal" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorOrdinal") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name")) (arm (PCon "Some" (PVar "ordinal")) () (EVar "ordinal")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "ordinal"))) (EApp (EVar "namedRuntimeCtor") (EVar "name")))))))
(DTypeSig false "ctorTypeId" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorTypeId" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "ty")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EApp (EVar "identityOf") (EVar "e")) "types")) (arm (PCon "Some" (PVar "id")) () (EVar "id")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: missing type identity ")) (EVar "ty")))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: missing constructor owner ")) (EVar "name"))))))
(DTypeSig true "isOptionCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOptionCtor" ((PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "Some"))) (EBinOp "==" (EVar "name") (ELit (LString "None")))))
(DTypeSig true "requireOptionNames" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "requireOptionNames" ((PVar "e")) (EIf (EApp (EApp (EVar "all") (EApp (EVar "optionNameHeld") (EVar "e"))) (EListLit (ELit (LString "Some")) (ELit (LString "None")))) (ELit LUnit) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a type other than `Option` declares the constructor `Some` or `None`")))))
(DTypeSig false "optionNameHeld" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "optionNameHeld" ((PVar "e") (PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "unambiguousRoster") (EVar "e")) (EVar "name"))) (EApp (EVar "isSome") (EApp (EApp (EVar "ctorArityOf") (EVar "e")) (EVar "name"))))))
(DTypeSig true "conHeadInfo" (TyFun (TyCon "CHead") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "conHeadInfo" ((PCon "HCon" (PVar "c") (PVar "a"))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "a"))))
(DFunDef false "conHeadInfo" ((PCon "HCons")) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)))))
(DFunDef false "conHeadInfo" ((PCon "HNil")) (EApp (EVar "Some") (ETuple (ELit (LString "Nil")) (ELit (LInt 0)))))
(DFunDef false "conHeadInfo" ((PCon "HTuple" (PVar "n"))) (EApp (EVar "Some") (ETuple (ELit (LString "$tuple")) (EVar "n"))))
(DFunDef false "conHeadInfo" (PWild) (EVar "None"))
(DTypeSig false "reservedRosterOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reservedRosterOf" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeBool") () (EVar "None")) (arm (PVar "owner") () (EApp (EVar "Some") (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "owner")))))))))
(DTypeSig true "switchIsExhaustive" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "switchIsExhaustive" (PWild (PList)) (EVar "False"))
(DFunDef false "switchIsExhaustive" ((PVar "e") (PVar "covered")) (EMatch (EApp (EApp (EVar "resolveRoster") (EVar "e")) (EVar "covered")) (arm (PCon "Some" (PVar "roster")) () (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "roster") "roNames")) (EApp (EApp (EVar "coveredBy") (EApp (EApp (EVar "omFromNames") (EVar "covered")) (EVar "omEmpty"))) (EFieldAccess (EVar "roster") "roNames")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "coveredCtorNames" (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "coveredCtorNames" ((PList)) (EListLit))
(DFunDef false "coveredCtorNames" ((PCons (PCon "CTBranch" (PVar "h") PWild) (PVar "rest"))) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EBinOp "::" (EVar "c") (EApp (EVar "coveredCtorNames") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "coveredCtorNames") (EVar "rest")))))
(DTypeSig false "reservedCtorArity" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "reservedCtorArity" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeBool") () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "arity")))))))
(DTypeSig false "ctorArityOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "ctorArityOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "reservedCtorArity") (EVar "name")) (arm (PCon "Some" (PVar "r")) () (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name")) (EIf (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "name")) (EVar "r")) (EApp (EVar "Some") (EVar "r")) (EVar "None")) (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "name"))) (EVar "None")))))
(DTypeSig false "ctorIsImmediate" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorIsImmediate" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ctorArityOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "a")) () (EBinOp "==" (EVar "a") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "ctorIsBoxed" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorIsBoxed" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ctorArityOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "a")) () (EBinOp ">" (EVar "a") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "ctorRepOfRoster" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "DiscRep"))))
(DFunDef false "ctorRepOfRoster" ((PVar "e") (PVar "roster")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "roster"))) (DoLet false false (PVar "imms") (EApp (EApp (EVar "filterList") (EApp (EVar "ctorIsImmediate") (EVar "e"))) (EVar "roster"))) (DoLet false false (PVar "ni") (EApp (EVar "listLen") (EVar "imms"))) (DoLet false false (PVar "nb") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EApp (EVar "ctorIsBoxed") (EVar "e"))) (EVar "roster")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EBinOp "+" (EVar "ni") (EVar "nb")) (EVar "n"))) (EVar "RepMixed") (EIf (EBinOp "==" (EVar "nb") (ELit (LInt 0))) (EVar "RepAllImm") (EIf (EBinOp "==" (EVar "ni") (ELit (LInt 0))) (EVar "RepAllBox") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 2))) (EMatch (EVar "imms") (arm (PList (PVar "c")) () (EApp (EVar "RepTwoSplit") (EVar "c"))) (arm PWild () (EVar "RepMixed"))) (EVar "RepMixed"))))))))
(DTypeSig false "rosterOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Roster"))))
(DFunDef false "rosterOf" ((PVar "e") (PVar "names")) (EApp (EApp (EApp (EVar "Roster") (EVar "names")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (EApp (EApp (EVar "ctorRepOfRoster") (EVar "e")) (EVar "names"))))
(DTypeSig false "coveredBy" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "coveredBy" ((PVar "roster") (PVar "names")) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "roster")))) (EVar "names")))
(DTypeSig false "sameRoster" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Roster") (TyCon "Bool"))))
(DFunDef false "sameRoster" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "a")) (EApp (EVar "listLen") (EFieldAccess (EVar "b") "roNames"))) (EApp (EApp (EVar "coveredBy") (EFieldAccess (EVar "b") "roSet")) (EVar "a"))))
(DTypeSig false "typeRoster" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Roster")))))
(DFunDef false "typeRoster" ((PVar "e") (PVar "ty")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EUnOp "!" (EFieldAccess (EVar "e") "typeRosters"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EVar "ty"))) (DoLet false false (PVar "found") (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "names")) (EApp (EApp (EApp (EVar "rosterOwnedBy") (EVar "e")) (EVar "ty")) (EVar "names"))) (EApp (EVar "Some") (EApp (EApp (EVar "rosterOf") (EVar "e")) (EVar "names"))) (EVar "None"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "typeRosters")) (EApp (EApp (EApp (EVar "omInsert") (EVar "ty")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "e") "typeRosters"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "rosterOwnedBy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "rosterOwnedBy" ((PVar "e") (PVar "ty") (PVar "roster")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "r")) (arm (PCon "Some" (PVar "t")) () (EBinOp "/=" (EVar "t") (EVar "ty"))) (arm (PCon "None") () (EVar "True"))))) (EVar "roster"))))
(DTypeSig false "unambiguousRoster" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Roster")))))
(DFunDef false "unambiguousRoster" ((PVar "e") (PVar "name")) (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "name"))) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "typeRoster") (EVar "e")) (EVar "ty"))) (ELam ((PVar "t")) (EMatch (EApp (EVar "reservedRosterOf") (EVar "name")) (arm (PCon "None") () (EApp (EVar "Some") (EVar "t"))) (arm (PCon "Some" (PVar "r")) () (EIf (EApp (EApp (EVar "sameRoster") (EVar "r")) (EVar "t")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))))))) (EApp (EApp (EVar "map") (EApp (EVar "rosterOf") (EVar "e"))) (EApp (EVar "reservedRosterOf") (EVar "name")))))
(DTypeSig false "resolveRoster" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Roster")))))
(DFunDef false "resolveRoster" (PWild (PList)) (EVar "None"))
(DFunDef false "resolveRoster" ((PVar "e") (PCons (PVar "c") (PVar "rest"))) (EMatch (EApp (EApp (EVar "unambiguousRoster") (EVar "e")) (EVar "c")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EVar "resolveRoster") (EVar "e")) (EVar "rest")))))
(DTypeSig true "discRepOfHead" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "DiscRep"))))))
(DFunDef false "discRepOfHead" ((PVar "e") (PVar "name") PWild (PVar "covered")) (EIf (EApp (EApp (EVar "any") (EVar "isOptionCtor")) (EBinOp "::" (EVar "name") (EVar "covered"))) (EIf (EApp (EApp (EVar "all") (EVar "isOptionCtor")) (EBinOp "::" (EVar "name") (EVar "covered"))) (EVar "RepOption") (EApp (EVar "mixedOptionTest") (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "discRepOfHead" ((PVar "e") (PVar "name") (PVar "a") (PVar "covered")) (EMatch (EApp (EApp (EVar "resolveRoster") (EVar "e")) (EVar "covered")) (arm (PCon "Some" (PVar "roster")) () (EIf (EApp (EApp (EVar "coveredBy") (EFieldAccess (EVar "roster") "roSet")) (EVar "covered")) (EFieldAccess (EVar "roster") "roRep") (EVar "RepMixed"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString "$tuple"))) (EBinOp ">=" (EVar "a") (ELit (LInt 1)))) (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "$tuple"))))) (EVar "covered"))) (EVar "RepAllBox") (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EListLit (ELit (LString "True")) (ELit (LString "False")))) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "True"))) (EBinOp "==" (EVar "c") (ELit (LString "False")))))) (EVar "covered"))) (EVar "RepAllImm") (EVar "RepMixed"))))))
(DTypeSig false "mixedOptionTest" (TyFun (TyCon "Emit") (TyCon "DiscRep")))
(DFunDef false "mixedOptionTest" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a constructor test covers `Some` or `None` beside another type's constructor")))) (DoExpr (EVar "RepOption"))))
(DTypeSig true "switchDiscRep" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyCon "DiscRep"))))
(DFunDef false "switchDiscRep" (PWild (PList)) (EVar "RepMixed"))
(DFunDef false "switchDiscRep" ((PVar "e") (PAs "branches" (PCons (PCon "CTBranch" (PVar "h") PWild) PWild))) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "a"))) () (EApp (EApp (EApp (EApp (EVar "discRepOfHead") (EVar "e")) (EVar "c")) (EVar "a")) (EApp (EVar "coveredCtorNames") (EVar "branches")))) (arm (PCon "None") () (EVar "RepMixed"))))
(DTypeSig true "ctag" (TyFun (TyCon "CExpr") (TyCon "String")))
(DFunDef false "ctag" ((PCon "CApp" PWild PWild PWild)) (ELit (LString "CApp (function application)")))
(DFunDef false "ctag" ((PCon "CLam" PWild PWild)) (ELit (LString "CLam (lambda)")))
(DFunDef false "ctag" ((PCon "CMatch" PWild PWild)) (ELit (LString "CMatch")))
(DFunDef false "ctag" ((PCon "CDecision" PWild PWild PWild)) (ELit (LString "CDecision (match)")))
(DFunDef false "ctag" ((PCon "CTuple" PWild)) (ELit (LString "CTuple")))
(DFunDef false "ctag" ((PCon "CList" PWild)) (ELit (LString "CList")))
(DFunDef false "ctag" ((PCon "CArray" PWild)) (ELit (LString "CArray")))
(DFunDef false "ctag" ((PCon "CRecord" PWild PWild)) (ELit (LString "CRecord")))
(DFunDef false "ctag" ((PCon "CFieldAccess" PWild PWild PWild PWild)) (ELit (LString "CFieldAccess")))
(DFunDef false "ctag" ((PCon "CRecordUpdate" PWild PWild PWild)) (ELit (LString "CRecordUpdate")))
(DFunDef false "ctag" ((PCon "CRangeList" PWild PWild PWild)) (ELit (LString "CRangeList")))
(DFunDef false "ctag" ((PCon "CRangeArray" PWild PWild PWild)) (ELit (LString "CRangeArray")))
(DFunDef false "ctag" ((PCon "CMethod" PWild PWild)) (ELit (LString "CMethod (typeclass dispatch)")))
(DFunDef false "ctag" ((PCon "CDict" PWild PWild)) (ELit (LString "CDict (dictionary)")))
(DFunDef false "ctag" ((PCon "CStatic" PWild)) (ELit (LString "CStatic")))
(DFunDef false "ctag" ((PCon "CVariantUpdate" PWild PWild PWild)) (ELit (LString "CVariantUpdate (named-field variant update)")))
(DFunDef false "ctag" (PWild) (ELit (LString "?")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "Emit" false) (mem "identityOf" false) (mem "Roster" true))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "DiscRep" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "ctorTagShift" false) (mem "reservedTypeBase" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false) (mem "runtimeRoster" false) (mem "runtimeCtorName" false) (mem "runtimeOwnerWord" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "declaredCtorOwner" false) (mem "declaredCtorOrdinal" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CTBranch" true) (mem "CHead" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "contains" false) (mem "filterList" false) (mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false))))
(DTypeSig true "ctorFieldTypeNamesOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorFieldTypeNamesOf" ((PVar "e") (PVar "con")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "con")) (EFieldAccess (EFieldAccess (EVar "e") "input") "ctorFieldIndex")) (arm (PCon "Some" (PVar "names")) () (EVar "names")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "isCtor" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCtor" ((PVar "e") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name"))))
(DTypeSig true "ctorTypeOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ctorTypeOf" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name")))
(DTypeSig true "ctorsOfType" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsOfType" ((PVar "e") (PVar "ty")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "e") "constructorFacts") "rosters")) (arm (PCon "Some" (PVar "cs")) () (EVar "cs")) (arm (PCon "None") () (EApp (EVar "runtimeCtorsOfType") (EVar "ty")))))
(DTypeSig false "runtimeCtorsOfType" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runtimeCtorsOfType" ((PVar "ty")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "owner")) (EIf (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EVar "owner")) (EApp (EVar "Some") (EVar "ty"))) (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "owner"))) (EListLit)))) (EListLit (EVar "RuntimeList") (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering"))))
(DTypeSig true "ctorArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorArity" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name"))))
(DTypeSig false "reservedTag" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "reservedTag" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (ELet false (PVar "fact") (EApp (EVar "runtimeCtorFact") (EVar "id")) (ELet false (PVar "slot") (EMatch (EFieldAccess (EVar "fact") "owner") (arm (PCon "RuntimeList") () (EApp (EVar "Some") (ELit (LInt 0)))) (arm (PCon "RuntimeOption") () (EApp (EVar "Some") (ELit (LInt 1)))) (arm (PCon "RuntimeResult") () (EApp (EVar "Some") (ELit (LInt 2)))) (arm (PCon "RuntimeOrdering") () (EApp (EVar "Some") (ELit (LInt 3)))) (arm PWild () (EVar "None"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "+" (EBinOp "*" (EBinOp "+" (EVar "reservedTypeBase") (EVar "n")) (EVar "ctorTagShift")) (EFieldAccess (EVar "fact") "ordinal")))) (EVar "slot")))))))
(DTypeSig true "cellTag" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "cellTag" ((PVar "e") (PVar "name")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "True"))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "name") (ELit (LString "False"))) (ELit (LInt 0)) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EListLit (ELit (LString "$tuple")) (ELit (LString "$ref")) (ELit (LString "$closure")))) (EApp (EVar "hashName") (EVar "name")) (EMatch (EApp (EVar "reservedTag") (EVar "name")) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "ctorTypeId") (EVar "e")) (EVar "name")) (EVar "ctorTagShift")) (EApp (EApp (EVar "ctorOrdinal") (EVar "e")) (EVar "name")))))))))
(DTypeSig false "ctorOrdinal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorOrdinal" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorOrdinal") (EFieldAccess (EVar "e") "constructorFacts")) (EVar "name")) (arm (PCon "Some" (PVar "ordinal")) () (EVar "ordinal")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "ordinal"))) (EApp (EVar "namedRuntimeCtor") (EVar "name")))))))
(DTypeSig false "ctorTypeId" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorTypeId" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "ty")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EApp (EVar "identityOf") (EVar "e")) "types")) (arm (PCon "Some" (PVar "id")) () (EVar "id")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: missing type identity ")) (EVar "ty")))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: missing constructor owner ")) (EVar "name"))))))
(DTypeSig true "isOptionCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOptionCtor" ((PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "Some"))) (EBinOp "==" (EVar "name") (ELit (LString "None")))))
(DTypeSig true "requireOptionNames" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "requireOptionNames" ((PVar "e")) (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "optionNameHeld") (EVar "e"))) (EListLit (ELit (LString "Some")) (ELit (LString "None")))) (ELit LUnit) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a type other than `Option` declares the constructor `Some` or `None`")))))
(DTypeSig false "optionNameHeld" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "optionNameHeld" ((PVar "e") (PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "unambiguousRoster") (EVar "e")) (EVar "name"))) (EApp (EVar "isSome") (EApp (EApp (EVar "ctorArityOf") (EVar "e")) (EVar "name"))))))
(DTypeSig true "conHeadInfo" (TyFun (TyCon "CHead") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "conHeadInfo" ((PCon "HCon" (PVar "c") (PVar "a"))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "a"))))
(DFunDef false "conHeadInfo" ((PCon "HCons")) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)))))
(DFunDef false "conHeadInfo" ((PCon "HNil")) (EApp (EVar "Some") (ETuple (ELit (LString "Nil")) (ELit (LInt 0)))))
(DFunDef false "conHeadInfo" ((PCon "HTuple" (PVar "n"))) (EApp (EVar "Some") (ETuple (ELit (LString "$tuple")) (EVar "n"))))
(DFunDef false "conHeadInfo" (PWild) (EVar "None"))
(DTypeSig false "reservedRosterOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reservedRosterOf" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeBool") () (EVar "None")) (arm (PVar "owner") () (EApp (EVar "Some") (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "owner")))))))))
(DTypeSig true "switchIsExhaustive" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "switchIsExhaustive" (PWild (PList)) (EVar "False"))
(DFunDef false "switchIsExhaustive" ((PVar "e") (PVar "covered")) (EMatch (EApp (EApp (EVar "resolveRoster") (EVar "e")) (EVar "covered")) (arm (PCon "Some" (PVar "roster")) () (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "roster") "roNames")) (EApp (EApp (EVar "coveredBy") (EApp (EApp (EVar "omFromNames") (EVar "covered")) (EVar "omEmpty"))) (EFieldAccess (EVar "roster") "roNames")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "coveredCtorNames" (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "coveredCtorNames" ((PList)) (EListLit))
(DFunDef false "coveredCtorNames" ((PCons (PCon "CTBranch" (PVar "h") PWild) (PVar "rest"))) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EBinOp "::" (EVar "c") (EApp (EVar "coveredCtorNames") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "coveredCtorNames") (EVar "rest")))))
(DTypeSig false "reservedCtorArity" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "reservedCtorArity" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeBool") () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "arity")))))))
(DTypeSig false "ctorArityOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "ctorArityOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "reservedCtorArity") (EVar "name")) (arm (PCon "Some" (PVar "r")) () (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name")) (EIf (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "name")) (EVar "r")) (EApp (EVar "Some") (EVar "r")) (EVar "None")) (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "name"))) (EVar "None")))))
(DTypeSig false "ctorIsImmediate" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorIsImmediate" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ctorArityOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "a")) () (EBinOp "==" (EVar "a") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "ctorIsBoxed" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorIsBoxed" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ctorArityOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "a")) () (EBinOp ">" (EVar "a") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "ctorRepOfRoster" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "DiscRep"))))
(DFunDef false "ctorRepOfRoster" ((PVar "e") (PVar "roster")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "roster"))) (DoLet false false (PVar "imms") (EApp (EApp (EVar "filterList") (EApp (EVar "ctorIsImmediate") (EVar "e"))) (EVar "roster"))) (DoLet false false (PVar "ni") (EApp (EVar "listLen") (EVar "imms"))) (DoLet false false (PVar "nb") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EApp (EVar "ctorIsBoxed") (EVar "e"))) (EVar "roster")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EBinOp "+" (EVar "ni") (EVar "nb")) (EVar "n"))) (EVar "RepMixed") (EIf (EBinOp "==" (EVar "nb") (ELit (LInt 0))) (EVar "RepAllImm") (EIf (EBinOp "==" (EVar "ni") (ELit (LInt 0))) (EVar "RepAllBox") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 2))) (EMatch (EVar "imms") (arm (PList (PVar "c")) () (EApp (EVar "RepTwoSplit") (EVar "c"))) (arm PWild () (EVar "RepMixed"))) (EVar "RepMixed"))))))))
(DTypeSig false "rosterOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Roster"))))
(DFunDef false "rosterOf" ((PVar "e") (PVar "names")) (EApp (EApp (EApp (EVar "Roster") (EVar "names")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (EApp (EApp (EVar "ctorRepOfRoster") (EVar "e")) (EVar "names"))))
(DTypeSig false "coveredBy" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "coveredBy" ((PVar "roster") (PVar "names")) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "roster")))) (EVar "names")))
(DTypeSig false "sameRoster" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Roster") (TyCon "Bool"))))
(DFunDef false "sameRoster" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "a")) (EApp (EVar "listLen") (EFieldAccess (EVar "b") "roNames"))) (EApp (EApp (EVar "coveredBy") (EFieldAccess (EVar "b") "roSet")) (EVar "a"))))
(DTypeSig false "typeRoster" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Roster")))))
(DFunDef false "typeRoster" ((PVar "e") (PVar "ty")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EUnOp "!" (EFieldAccess (EVar "e") "typeRosters"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EVar "ty"))) (DoLet false false (PVar "found") (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "names")) (EApp (EApp (EApp (EVar "rosterOwnedBy") (EVar "e")) (EVar "ty")) (EVar "names"))) (EApp (EVar "Some") (EApp (EApp (EVar "rosterOf") (EVar "e")) (EVar "names"))) (EVar "None"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "typeRosters")) (EApp (EApp (EApp (EVar "omInsert") (EVar "ty")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "e") "typeRosters"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "rosterOwnedBy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "rosterOwnedBy" ((PVar "e") (PVar "ty") (PVar "roster")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "r")) (arm (PCon "Some" (PVar "t")) () (EBinOp "/=" (EVar "t") (EVar "ty"))) (arm (PCon "None") () (EVar "True"))))) (EVar "roster"))))
(DTypeSig false "unambiguousRoster" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Roster")))))
(DFunDef false "unambiguousRoster" ((PVar "e") (PVar "name")) (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "name"))) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "typeRoster") (EVar "e")) (EVar "ty"))) (ELam ((PVar "t")) (EMatch (EApp (EVar "reservedRosterOf") (EVar "name")) (arm (PCon "None") () (EApp (EVar "Some") (EVar "t"))) (arm (PCon "Some" (PVar "r")) () (EIf (EApp (EApp (EVar "sameRoster") (EVar "r")) (EVar "t")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rosterOf") (EVar "e"))) (EApp (EVar "reservedRosterOf") (EVar "name")))))
(DTypeSig false "resolveRoster" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Roster")))))
(DFunDef false "resolveRoster" (PWild (PList)) (EVar "None"))
(DFunDef false "resolveRoster" ((PVar "e") (PCons (PVar "c") (PVar "rest"))) (EMatch (EApp (EApp (EVar "unambiguousRoster") (EVar "e")) (EVar "c")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EVar "resolveRoster") (EVar "e")) (EVar "rest")))))
(DTypeSig true "discRepOfHead" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "DiscRep"))))))
(DFunDef false "discRepOfHead" ((PVar "e") (PVar "name") PWild (PVar "covered")) (EIf (EApp (EApp (EDictApp "any") (EVar "isOptionCtor")) (EBinOp "::" (EVar "name") (EVar "covered"))) (EIf (EApp (EApp (EDictApp "all") (EVar "isOptionCtor")) (EBinOp "::" (EVar "name") (EVar "covered"))) (EVar "RepOption") (EApp (EVar "mixedOptionTest") (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "discRepOfHead" ((PVar "e") (PVar "name") (PVar "a") (PVar "covered")) (EMatch (EApp (EApp (EVar "resolveRoster") (EVar "e")) (EVar "covered")) (arm (PCon "Some" (PVar "roster")) () (EIf (EApp (EApp (EVar "coveredBy") (EFieldAccess (EVar "roster") "roSet")) (EVar "covered")) (EFieldAccess (EVar "roster") "roRep") (EVar "RepMixed"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString "$tuple"))) (EBinOp ">=" (EVar "a") (ELit (LInt 1)))) (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "$tuple"))))) (EVar "covered"))) (EVar "RepAllBox") (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EListLit (ELit (LString "True")) (ELit (LString "False")))) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "True"))) (EBinOp "==" (EVar "c") (ELit (LString "False")))))) (EVar "covered"))) (EVar "RepAllImm") (EVar "RepMixed"))))))
(DTypeSig false "mixedOptionTest" (TyFun (TyCon "Emit") (TyCon "DiscRep")))
(DFunDef false "mixedOptionTest" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a constructor test covers `Some` or `None` beside another type's constructor")))) (DoExpr (EVar "RepOption"))))
(DTypeSig true "switchDiscRep" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyCon "DiscRep"))))
(DFunDef false "switchDiscRep" (PWild (PList)) (EVar "RepMixed"))
(DFunDef false "switchDiscRep" ((PVar "e") (PAs "branches" (PCons (PCon "CTBranch" (PVar "h") PWild) PWild))) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "a"))) () (EApp (EApp (EApp (EApp (EVar "discRepOfHead") (EVar "e")) (EVar "c")) (EVar "a")) (EApp (EVar "coveredCtorNames") (EVar "branches")))) (arm (PCon "None") () (EVar "RepMixed"))))
(DTypeSig true "ctag" (TyFun (TyCon "CExpr") (TyCon "String")))
(DFunDef false "ctag" ((PCon "CApp" PWild PWild PWild)) (ELit (LString "CApp (function application)")))
(DFunDef false "ctag" ((PCon "CLam" PWild PWild)) (ELit (LString "CLam (lambda)")))
(DFunDef false "ctag" ((PCon "CMatch" PWild PWild)) (ELit (LString "CMatch")))
(DFunDef false "ctag" ((PCon "CDecision" PWild PWild PWild)) (ELit (LString "CDecision (match)")))
(DFunDef false "ctag" ((PCon "CTuple" PWild)) (ELit (LString "CTuple")))
(DFunDef false "ctag" ((PCon "CList" PWild)) (ELit (LString "CList")))
(DFunDef false "ctag" ((PCon "CArray" PWild)) (ELit (LString "CArray")))
(DFunDef false "ctag" ((PCon "CRecord" PWild PWild)) (ELit (LString "CRecord")))
(DFunDef false "ctag" ((PCon "CFieldAccess" PWild PWild PWild PWild)) (ELit (LString "CFieldAccess")))
(DFunDef false "ctag" ((PCon "CRecordUpdate" PWild PWild PWild)) (ELit (LString "CRecordUpdate")))
(DFunDef false "ctag" ((PCon "CRangeList" PWild PWild PWild)) (ELit (LString "CRangeList")))
(DFunDef false "ctag" ((PCon "CRangeArray" PWild PWild PWild)) (ELit (LString "CRangeArray")))
(DFunDef false "ctag" ((PCon "CMethod" PWild PWild)) (ELit (LString "CMethod (typeclass dispatch)")))
(DFunDef false "ctag" ((PCon "CDict" PWild PWild)) (ELit (LString "CDict (dictionary)")))
(DFunDef false "ctag" ((PCon "CStatic" PWild)) (ELit (LString "CStatic")))
(DFunDef false "ctag" ((PCon "CVariantUpdate" PWild PWild PWild)) (ELit (LString "CVariantUpdate (named-field variant update)")))
(DFunDef false "ctag" (PWild) (ELit (LString "?")))
