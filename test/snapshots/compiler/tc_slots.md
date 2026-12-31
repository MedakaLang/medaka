# META
source_lines=135
stages=DESUGAR,MARK
# SOURCE
-- tc_slots: the predicates a binder takes a dictionary for: the slots of a constrained
-- function and of a method, the declared constraints they are read from, a method's scheme row
-- with its slots, and the givens a scope's slots supply.  Data only.
--
-- Closure rule: this module imports no other `tc_*` module.

import frontend.ast.{Ty(..), TabKey(..)}
import types.repr.{IfaceRef(..), Mono(..), Scheme(..)}
import support.ordmap.{OrdMap, omEmpty}
import map.{Map}
import types.evidence.{EvidenceBinderId(..)}
import types.registry.{regEmpty, Registry}

-- One dictionary slot of a constrained callee: the interface that the slot discharges,
-- with the scheme variable it is keyed on.  They are one value so that no reader holds
-- the ids and the interfaces as two lists that could differ in length.
--
-- [csId] is 0 for a predicate over no type variable: its lead is its first argument.
public export data CSlot = CSlot { csIface : IfaceRef, csId : Int }

-- The argument vector of a dictionary slot.  `PSArgsUnknown` says that no vector was
-- recorded for the slot, and `PSArgsKnown []` that its predicate has no argument; an
-- `Option` would let `optionOr []` make one of the other.
-- lint-disable-next-line rule-clone-type
public export data PredicateSlotArgs = PSArgsUnknown | PSArgsKnown (List Mono)

-- [psBoundIds] holds the predicate's quantified variables in order, the lead one first.
public export data PredicateSlot = PredicateSlot {
  psIface : IfaceRef,
  psArgs : PredicateSlotArgs,
  psBoundIds : List Int,
}

-- One method-level predicate and the stable positions of every quantified variable
-- it mentions.  The positions, unlike allocation-local tyvar ids, survive the
-- separate scheme builds used by module discovery and final elaboration.
-- [mpsRowIds] and [mpsAuthIds] are every row and authority variable the scheme
-- the predicate was built with quantifies, in scheme order, so an occurrence's
-- rows and authorities pair with them by position.
public export data MethodPredicateSlot = MethodPredicateSlot {
  mpsPredicate : PredicateSlot,
  mpsPositions : List Int,
  mpsRowIds : List Int,
  mpsAuthIds : List Int,
}

-- The interface predicate attached to an ordinary return method before call-site
-- instantiation.  Every interface formal occupies one ordered position.  An absent
-- formal stays absent: no fresh inference variable is manufactured for a name the
-- method scheme does not quantify.  The occurrence's own variable for it is the
-- request's `mrrOmitted`.
public export data MethodPredicateTemplate = MethodPredicateTemplate {
  mptInterface : IfaceRef,
  mptArguments : List (Option Mono),
}

-- One interface-method declaration, its scheme, and the method-level predicate slots
-- built from that scheme's own type-variable allocation.  Rows stay local to environment
-- setup: they carry live cells and are not a cache or published solver artifact.
public export data MethodSchemeRow = MethodSchemeRow {
  msrIface : IfaceRef,
  msrName : String,
  msrTyparams : List String,
  msrType : Ty,
  msrScheme : Scheme,
  msrPredicateTemplate : MethodPredicateTemplate,
  msrMethodSlots : List MethodPredicateSlot,
}

-- How many of a constrained callee's slots came before those that the transitive super
-- expansion appended.  An inferred slot counts as well as a written one.
--
-- `CDPUnknown` says that no count was recorded, which is neither a count of 0, a state
-- that is recorded, nor an `Option` that `optionOr 0` could turn into one.
-- lint-disable-next-line rule-clone-type
public export data CDeclaredPrefix = CDPUnknown | CDPLen Int

-- What one lookup of a callee's constraint gives: its slots, the count before the super
-- expansion, and the slots' argument vectors.  All three come from one entry, because
-- separate lookups could take them from different modules' entries.  [cdArgs] is a prefix
-- of [cdSlots]: a slot past its end has no recoverable vector (`zipSlotVecs`).
public export data CDeclared = CDeclared {
  cdSlots : List CSlot,
  cdPrefix : CDeclaredPrefix,
  cdArgs : List (List Mono),
}

-- The method rows of the interfaces a drive has read, and what the modules ask of
-- them.  A row's scheme is quantified, so one row serves every module that names its
-- method; its predicate slots name the variables of that scheme and go with it.
public export data MethodRowUniverse = MethodRowUniverse {
  mruRows : Registry MethodSchemeRow,  -- by interface identity and method (`methodRowsByIdentity`)
  mruIfaces : OrdMap Unit,  -- the interfaces built, by rendered identity
  mruSlots : OrdMap (Option (List MethodPredicateSlot)),  -- each row's own slots by `methodSlotKey`, for the rows that have some
  mruNumLit : Option MethodSchemeRow,  -- the row a numeric literal is modelled through (`pickNumLitRow`)
  mruReturnPos : OrdMap Unit,  -- the methods no argument of which mentions the interface (`returnPosMethodNames`)
}

export
emptyMethodRowUniverse : MethodRowUniverse
emptyMethodRowUniverse = MethodRowUniverse {
  mruRows = regEmpty,
  mruIfaces = omEmpty,
  mruSlots = omEmpty,
  mruNumLit = None,
  mruReturnPos = omEmpty,
}

-- One given: the predicate a dictionary parameter discharges, and the parameter.  The
-- predicate is a `PredicateSlot`, whose `psIface` carries the interface's identity beside
-- its spelling and whose `psArgs` is the whole argument vector (`slotStates`).
--
-- Ownership is nominal: `geBinder` carries the binding scope and slot ordinal.
-- Readers prove that binder scope is the goal scope or one of its lexical ancestors;
-- rendering to the existing `$dict_<owner>_<slot>` ABI spelling happens only after a
-- final assumption answer has been chosen.
public export data GivenEntry = GivenEntry {
  geSlot : PredicateSlot,
  geBinder : EvidenceBinderId,
  geProvenance : GivenProvenance,
}

-- The givens one scope declares, newest first: all of them, and those of each interface by
-- its declaration identity (`tc_env.oblIfaceKey`), which is how a goal reads them.
public export data ScopeGivens = ScopeGivens {
  sgAll : List GivenEntry,
  sgByIface : Map TabKey (List GivenEntry),
}

-- A given is either declared (a signature slot, an impl `requires` slot) or the
-- projection of a declared given onto one of its interface's transitive supers.
public export data GivenProvenance =
  | DirectGiven
  | ProjectedGiven EvidenceBinderId (List Int)
  deriving (Eq)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true))))
(DUse false (UseGroup ("types" "registry") ((mem "regEmpty" false) (mem "Registry" false))))
(DData Public "CSlot" () ((variant "CSlot" (ConNamed (field "csIface" (TyCon "IfaceRef")) (field "csId" (TyCon "Int"))))) ())
(DData Public "PredicateSlotArgs" () ((variant "PSArgsUnknown" (ConPos)) (variant "PSArgsKnown" (ConPos (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DData Public "PredicateSlot" () ((variant "PredicateSlot" (ConNamed (field "psIface" (TyCon "IfaceRef")) (field "psArgs" (TyCon "PredicateSlotArgs")) (field "psBoundIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "MethodPredicateSlot" () ((variant "MethodPredicateSlot" (ConNamed (field "mpsPredicate" (TyCon "PredicateSlot")) (field "mpsPositions" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsRowIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsAuthIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "MethodPredicateTemplate" () ((variant "MethodPredicateTemplate" (ConNamed (field "mptInterface" (TyCon "IfaceRef")) (field "mptArguments" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))))))) ())
(DData Public "MethodSchemeRow" () ((variant "MethodSchemeRow" (ConNamed (field "msrIface" (TyCon "IfaceRef")) (field "msrName" (TyCon "String")) (field "msrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "msrType" (TyCon "Ty")) (field "msrScheme" (TyCon "Scheme")) (field "msrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "msrMethodSlots" (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) ())
(DData Public "CDeclaredPrefix" () ((variant "CDPUnknown" (ConPos)) (variant "CDPLen" (ConPos (TyCon "Int")))) ())
(DData Public "CDeclared" () ((variant "CDeclared" (ConNamed (field "cdSlots" (TyApp (TyCon "List") (TyCon "CSlot"))) (field "cdPrefix" (TyCon "CDeclaredPrefix")) (field "cdArgs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "MethodRowUniverse" () ((variant "MethodRowUniverse" (ConNamed (field "mruRows" (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow"))) (field "mruIfaces" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mruSlots" (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mruNumLit" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "mruReturnPos" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "emptyMethodRowUniverse" (TyCon "MethodRowUniverse"))
(DFunDef false "emptyMethodRowUniverse" () (ERecordCreate "MethodRowUniverse" ((fa "mruRows" (EVar "regEmpty")) (fa "mruIfaces" (EVar "omEmpty")) (fa "mruSlots" (EVar "omEmpty")) (fa "mruNumLit" (EVar "None")) (fa "mruReturnPos" (EVar "omEmpty")))))
(DData Public "GivenEntry" () ((variant "GivenEntry" (ConNamed (field "geSlot" (TyCon "PredicateSlot")) (field "geBinder" (TyCon "EvidenceBinderId")) (field "geProvenance" (TyCon "GivenProvenance"))))) ())
(DData Public "ScopeGivens" () ((variant "ScopeGivens" (ConNamed (field "sgAll" (TyApp (TyCon "List") (TyCon "GivenEntry"))) (field "sgByIface" (TyApp (TyApp (TyCon "Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "GivenEntry"))))))) ())
(DData Public "GivenProvenance" () ((variant "DirectGiven" (ConPos)) (variant "ProjectedGiven" (ConPos (TyCon "EvidenceBinderId") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "GivenProvenance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DirectGiven") (PCon "DirectGiven")) () (EVar "True")) (arm (PTuple (PCon "ProjectedGiven" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ProjectedGiven" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true))))
(DUse false (UseGroup ("types" "registry") ((mem "regEmpty" false) (mem "Registry" false))))
(DData Public "CSlot" () ((variant "CSlot" (ConNamed (field "csIface" (TyCon "IfaceRef")) (field "csId" (TyCon "Int"))))) ())
(DData Public "PredicateSlotArgs" () ((variant "PSArgsUnknown" (ConPos)) (variant "PSArgsKnown" (ConPos (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DData Public "PredicateSlot" () ((variant "PredicateSlot" (ConNamed (field "psIface" (TyCon "IfaceRef")) (field "psArgs" (TyCon "PredicateSlotArgs")) (field "psBoundIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "MethodPredicateSlot" () ((variant "MethodPredicateSlot" (ConNamed (field "mpsPredicate" (TyCon "PredicateSlot")) (field "mpsPositions" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsRowIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsAuthIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "MethodPredicateTemplate" () ((variant "MethodPredicateTemplate" (ConNamed (field "mptInterface" (TyCon "IfaceRef")) (field "mptArguments" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))))))) ())
(DData Public "MethodSchemeRow" () ((variant "MethodSchemeRow" (ConNamed (field "msrIface" (TyCon "IfaceRef")) (field "msrName" (TyCon "String")) (field "msrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "msrType" (TyCon "Ty")) (field "msrScheme" (TyCon "Scheme")) (field "msrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "msrMethodSlots" (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) ())
(DData Public "CDeclaredPrefix" () ((variant "CDPUnknown" (ConPos)) (variant "CDPLen" (ConPos (TyCon "Int")))) ())
(DData Public "CDeclared" () ((variant "CDeclared" (ConNamed (field "cdSlots" (TyApp (TyCon "List") (TyCon "CSlot"))) (field "cdPrefix" (TyCon "CDeclaredPrefix")) (field "cdArgs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "MethodRowUniverse" () ((variant "MethodRowUniverse" (ConNamed (field "mruRows" (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow"))) (field "mruIfaces" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mruSlots" (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mruNumLit" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "mruReturnPos" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "emptyMethodRowUniverse" (TyCon "MethodRowUniverse"))
(DFunDef false "emptyMethodRowUniverse" () (ERecordCreate "MethodRowUniverse" ((fa "mruRows" (EVar "regEmpty")) (fa "mruIfaces" (EVar "omEmpty")) (fa "mruSlots" (EVar "omEmpty")) (fa "mruNumLit" (EVar "None")) (fa "mruReturnPos" (EVar "omEmpty")))))
(DData Public "GivenEntry" () ((variant "GivenEntry" (ConNamed (field "geSlot" (TyCon "PredicateSlot")) (field "geBinder" (TyCon "EvidenceBinderId")) (field "geProvenance" (TyCon "GivenProvenance"))))) ())
(DData Public "ScopeGivens" () ((variant "ScopeGivens" (ConNamed (field "sgAll" (TyApp (TyCon "List") (TyCon "GivenEntry"))) (field "sgByIface" (TyApp (TyApp (TyCon "Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "GivenEntry"))))))) ())
(DData Public "GivenProvenance" () ((variant "DirectGiven" (ConPos)) (variant "ProjectedGiven" (ConPos (TyCon "EvidenceBinderId") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "GivenProvenance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DirectGiven") (PCon "DirectGiven")) () (EVar "True")) (arm (PTuple (PCon "ProjectedGiven" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ProjectedGiven" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
