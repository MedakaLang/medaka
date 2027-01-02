# META
source_lines=1460
stages=DESUGAR,MARK
# SOURCE
-- tc_infer_records: the helpers the record arms call: field-owner resolution, field-shape
-- conflicts, record instantiation, the record error emitters and the field-name suggestion, and the
-- stamped record head (`stampedRecordHead`); the nine record arms themselves (`inferRecordCreate`,
-- `inferFieldAccess`, `inferValueField`, `inferRecordUpdate*`) and their field-assignment helpers
-- (`flowFieldAssign`, `unifyFieldAssignsIdx`) are members of the `tc_infer` recursion.
--
-- Spec: language-design Data Types, Sum Types (Variants with Named Fields), Product Types (record
-- construction, access, update).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_infer`, `tc_elab`,
-- `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_term_env.{lookupBuiltBy, lookupRecordByName}
import types.tc_scheme.{freshSubst, freshRecordRows, freshInferenceAuthvar}
import types.tc_diag_text.{
  abstractFieldMsg, noMethodsHelp, ambiguousFieldDeclsMsg,
  existentialFieldReadMsg, fieldFixFrom, fieldNotInAllCtorsMsg,
  fieldPositionDiffersMsg, fieldTypeDiffersMsg, missingFieldMsg,
  repeatedFieldMsg, partialExistentialUpdateMsg, undeclaredFieldMsg,
  fieldOfFunctionMsg, unknownFieldMsg, unknownRecordMsg, updateMultiCtorMsg,
  variantUpdateBaseHelp, variantUpdateBaseMsg, variantUpdateOtherCtorMsg
}
import types.tc_unify.{unifyIn}
import types.tc_goals.{MethodInstantiationSubst(..)}
import types.tc_types.{DynCtx, GraphCtx, ModuleCtx, TcEnv}
import types.tc_diag.{
  ppTypeHere, pushTypeError, pushTypeErrorAt, pushTypeErrorHelp,
  pushTypeErrorHelpFixAt
}
import types.tc_decl_envs.{
  CtorFieldConflict(..), RecordInfo(..), RecordSubst(..)
}
import types.tc_slot_variance.{producedSlotCovariants}
import types.tc_mono.{
  authCellsIn, authSame, headTyconMono, headTyconNameMono, monoSameGiven,
  recordAuthCells, recordOwnerModule, recordResultMono, rowSame, substMono,
  tyvarId
}
import types.tc_env.{recordCandInfo}
import types.tc_vars.{freshVar, poisonMismatchVars}
import support.diag_codes.{DiagCode(..)}
import types.effect_authority.{
  Authority(..), Authvar(..), authIsTop, authTop, authvarDomain, authvarId
}
import types.effect_rows.{EffRow(..), Effvar(..), effvarId}
import frontend.ast.{
  Expr(..), FieldAssign(..), Ident(..), Loc, NameRef(..), Ns(..), TabKey(..),
  TyConOrigin(..), identModule, identityName, mkIdent, stripLocE
}
import types.registry.{
  HeadKey(..),
  headKeyTag,
  headKeyIdent,
  headKeyDecl,
  headKeyDecl,
  spCandsOf,
  spRows,
}
import types.repr.{Mono(..), normalize}
import support.ordmap.{
  omEmpty, omHasKey, omInsert, omKeys, omLookup, omSize, OrdMap
}
import types.effect_domain.{Param(..)}
import map.{Map}
import support.util.{
  anyList,
  contains,
  dedupBy,
  typoWithin,
  fieldsHelp,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  orElseOpt,
  sortUniqS,
}
import list.{elemIndex, head, findMap}
import types.private_mangle.{isReservedCtor, mangledName}
import types.route_key.{typeTagOf}
import frontend.exhaust.{oGetCtors}
import map as IdMap

export
fieldAssignNamePair : FieldAssign -> (String, Unit)
fieldAssignNamePair (FieldAssign fn _) = (fn, ())

export
assignedFieldNames : List FieldAssign -> List String
assignedFieldNames fields = map (fa => fst (fieldAssignNamePair fa)) fields

-- TYPECHECK-AUDIT OBS4: every declared field must be supplied in a record
-- construction.  Walk the declared fields, check each name is present
-- among the supplied `FieldAssign` list; push MissingField for any absent one.
-- `supplied` is the SET of supplied field names (built once by the caller), so the
-- membership test is O(log N) instead of a per-declared-field O(N) list scan — a single
-- N-field construction was O(N x N) here (issue #980).  Declared order is still walked
-- in order, so the missing-field errors are pushed in exactly the old order.
export
checkMissingFields : ModuleCtx -> String -> List String -> OrdMap Unit -> Unit
checkMissingFields mctx rname xs0 supplied = go xs0
  where
    go [] = ()
    go (fname :: rest)
      | omHasKey fname supplied = go rest
      | otherwise =
        pushTypeError mctx TMissingField (missingFieldMsg fname rname)
        go rest

-- A field given two values has no one value to store; each assignment after the
-- first is an error at its value.
export
checkRepeatedFields : ModuleCtx -> String -> List FieldAssign -> Unit
checkRepeatedFields mctx rname fields0 = go omEmpty fields0
  where
    go _ [] = ()
    go seen ((FieldAssign fname value) :: rest)
      | omHasKey fname seen =
        let loc = match value
          ELoc l _ => Some l
          _ => None
        pushTypeErrorAt mctx TRepeatedField loc (repeatedFieldMsg fname rname)
        go seen rest
      | otherwise = go (omInsert fname () seen) rest

-- ── #2839: the stamp names the record by IDENTITY, not by a spelling ─────────
-- The head this node carries downstream is the selected record's
-- OWNER-QUALIFIED name (`<owner module>__<record name>`), never the bare
-- registry key.
--
-- Both emitters pick a field's offset by `(record head, label)`, so two modules
-- declaring same-named records with their fields in opposite orders are
-- distinguishable at the emitter only if this stamp distinguishes them.  The
-- registry key alone does not: it is the record's DECL name, which is bare
-- unless `types/private_mangle.mdk` renamed it first.  Deriving the
-- qualification from the record's OWN declaring module makes the stamp's
-- cross-module identity a property of the declaration instead of a side effect
-- of the mangler having run before elaboration
-- (`compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §1 L2).
--
-- The spelling is the MANGLER'S, and it reuses the mangler's own rename decision
-- rather than restating it, so the two cannot drift: a reserved fixed-tag
-- constructor is never renamed, every other one is qualified with its owner.
--
-- The qualification happens exactly once, and here is where.  This is the only
-- writer of the head a downstream reader sees: `types/private_mangle.mdk`'s
-- `renameScoped` deliberately passes the `EFieldAccess`/`ERecordUpdate` site ids
-- through (see its note there).  A second application would have to guess whether
-- the first had already run, and a prefix test is not that fact: a record whose
-- SOURCE name already carries its own module's prefix (`data Mm__Cfg` beside
-- `data Cfg` in module `Mm`) reads as "already qualified" and collides with its
-- sibling — measured, the built binary projected the sibling's slot at exit 0 on
-- a program the parent commit REFUSED.
--
-- The one pass that still renames a constructor BEFORE elaboration,
-- `mangleCtorCollisions`, cannot be observed through this cell: its drivers are
-- `eval`, `core_ir_eval` and `test`, and all three discard the record-name field
-- (`eval (EFieldAccess e field _)`, `ceval (CFieldAccess e field _)`).  The sole
-- reader is the emitter, reached only through drivers that elaborate unmangled.
export
stampedRecordHead : String -> RecordInfo -> String
stampedRecordHead rname ri = match recordOwnerModule ri
  None => rname
  Some mid => ownerQualifiedHead mid rname

-- The name the mangler gives a record head owned by `mid` — the same two-case
-- decision `buildUnitCtorRenameMap` makes, and nothing else.  NOT idempotent, and
-- deliberately so: idempotence would require a test for "has this already been
-- qualified?", the only available test is a prefix guess, and the guess is wrong
-- for a record the author named `<mid>__<something>`.  Applied once, from the
-- record's own declaring module, it needs no such test — see `stampedRecordHead`.
ownerQualifiedHead : String -> String -> String
ownerQualifiedHead mid name
  | isReservedCtor name = name
  | otherwise = mangledName mid name

-- the field's type from a resolved record `rname`, given the (already-inferred)
-- receiver type `te` to unify against the record's instantiated result type.  A
-- field absent from a KNOWN record names it (mirrors the oracle's record resolution,
-- which raises UnknownField with the resolved record name).
export
inferFieldOfRecord : DynCtx -> Mono -> String -> RecordInfo -> String -> Mono
inferFieldOfRecord dyn te rname ri fname =
  let sr = instantiateRecordShared dyn.dcModule ri
  unifyIn dyn te (snd sr)
  match omLookup fname (recordFieldMap ri)
    Some fm =>
      checkFieldReadOpens dyn.dcModule rname fname ri fm
      substRecordField dyn.dcModule.mcGraph (fst sr) fm
    None => unknownFieldFresh dyn.dcModule fname rname (recordFieldNames ri)

-- The type of `.fname` on a value of the type [te], for a reader that asks after
-- the access itself was judged: a type that settles no record answers nothing.
export
fieldTypeOf : DynCtx -> Mono -> String -> Option Mono
fieldTypeOf dyn known fname = do
  let te = normalize known
  name <- headTyconNameMono te
  ri <- match lookupRecordForReceiver dyn.dcModule te name
    Some ri => Some ri
    None =>
      map
        snd
        (ownerDeclOfReceiver
          dyn.dcModule
          te
          fname
          (fieldOwnerNames dyn.dcModule fname))
  fm <- omLookup fname (recordFieldMap ri)
  let (sub, own) = instantiateRecordShared dyn.dcModule ri
  let _ = unifyIn dyn te own
  Some (substRecordField dyn.dcModule.mcGraph sub fm)

-- A read hides nothing but opens nothing either: it sees a field under an
-- existential binder at the domain's top, which is a larger type only where the
-- field produces the binder (`String @p`, `<Net p>`).  A field that takes it, as
-- a function's parameter or an index, would accept a value the binder never
-- admitted.
checkFieldReadOpens : ModuleCtx ->
  String ->
  String ->
  RecordInfo ->
  Mono ->
  Unit
checkFieldReadOpens mctx rname fname (RecordInfo _ authIds _ _ _) fm =
  let hidden =
    filterList
      (id => IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value)
      authIds
  if isNonEmptyL hidden && not (onlyProduces mctx hidden fm) then
    pushTypeError
      mctx
      TAuthorityExistentialScope
      (existentialFieldReadMsg rname fname)

-- Every occurrence of the authorities [ids] in [t] is one a value of that type
-- produces.
onlyProduces : ModuleCtx -> List Int -> Mono -> Bool
onlyProduces mctx ids t = go True t
  where
    -- [produced] says whether a value of this part of [t] is produced.
    go produced part = match normalize part
      TFun a row b =>
        go (not produced) a
          && (produced || not (mentionsAuthority ids (TEff row)))
          && go produced b
      TApp f x =>
        go produced f
          && (match producedSlotCovariants mctx f
            True :: _ => go produced x
            _ => not (mentionsAuthority ids x))
      TQual inner q =>
        go produced inner && (produced || not (mentionsAuthority ids (TAuth q)))
      other => produced || not (mentionsAuthority ids other)

mentionsAuthority : List Int -> Mono -> Bool
mentionsAuthority ids t =
  let cells = authCellsIn t empty
  anyList (id => IdMap.has id cells) ids

-- ── #1468: `.f` on a type whose constructors DISAGREE about `f` is rejected ──
--
-- The resolution ladder above answers "WHICH declaration does `.f` mean"; it never
-- asked whether the receiver's TYPE entitles anyone to ask.  For
-- `data T = | A { x : Int } | B { z : Int }`, `x` has exactly ONE owner, so
-- `resolveFieldByOwners`' singleton arm hands back `A` with full confidence and the
-- later unify is SATISFIED — the receiver really is a `T` — and `check` exits 0.
-- A `T` value carries no static constructor tag, so the emitted code reads slot 0
-- unconditionally: measured on this base, `getX (B { z = 99 })` printed `v=99`, and
-- with `B { z : String }` the same program printed a heap address as an `Int`.
-- `medaka run` already refuses (`E-PANIC unknown field: x`) because the interpreter
-- resolves fields BY NAME; this restores agreement by refusing EARLIER, at typecheck.
--
-- The guard answers three questions about `f` across the receiver type's
-- constructors (`ctorFieldConflict`): does some constructor withhold `f`, do
-- two constructors that declare it place it at different positions, and do two
-- declare it with different types?  Both emitters read `.f` at the selected
-- constructor's declaration-order index with no tag test, and the access is
-- typed by that constructor's declaration, so any disagreement reads the wrong
-- slot, or reads the right slot at the wrong type, for some value of the type
-- (#1468, #1465, #3726).  A field every constructor declares at ONE position
-- with ONE type has one slot and one type for every value, so the access stays
-- legal.
--
-- The head equality is a cascade guard, not a correctness one.  `te`'s head is
-- compared against the SELECTED record's own result head, so the guard speaks only
-- when the receiver genuinely IS a value of the declaring type.  A receiver of some
-- OTHER type reached this arm through the owner ladder's deliberate
-- "pick-one-so-unify-complains" fall-through and already has its mismatch; adding a
-- constructor-set error on top of it would be noise.  `headTyconMono`'s `None` (an
-- unstamped or non-`TCon` head) decides nothing, per the absence rule
-- `recordCandIsReceiverDecl` documents.
export
fieldSelectionWellTyped : ModuleCtx ->
  Mono ->
  String ->
  RecordInfo ->
  String ->
  Mono ->
  Mono
fieldSelectionWellTyped mctx te rname ri fname ft =
  match ctorFieldConflictHere mctx te rname ri fname
    None => ft
    Some conflict =>
      pushCtorFieldConflict
        mctx
        fname
        (optionOr rname (headTyconNameMono te))
        conflict
      -- Same poisoned placeholder `unknownFieldFresh` returns: the access is already
      -- explained, so don't let its result var pile a second cascade on top.
      let v = freshVar mctx ()
      poisonMismatchVars mctx v v
      v

-- The conflict, if any, among the constructors sharing the receiver's head.
-- `ctorSiblingWithholdingName` is the SAME withheld test
-- `narrowingBlockedByCtorSibling` asks in the multi-owner arm, so the two paths
-- cannot drift about what "a sibling withholds it" means.
ctorFieldConflictHere : ModuleCtx ->
  Mono ->
  String ->
  RecordInfo ->
  String ->
  Option CtorFieldConflict
ctorFieldConflictHere mctx te rname ri fname = do
  hk <- headTyconMono te
  if Some hk == headTyconMono (recordResultMono ri) then
    ctorFieldConflict mctx hk fname rname
  else
    None

ctorFieldConflict : ModuleCtx ->
  HeadKey ->
  String ->
  String ->
  Option CtorFieldConflict
ctorFieldConflict mctx hk fname rname =
  match ctorSiblingWithholdingName mctx (Some hk) fname rname
    Some sib => Some (CtorWithholds sib)
    None => match ctorsOfHead mctx hk
      Some (ctors@(_ :: _ :: _)) =>
        let held = ctorFieldSlots mctx hk fname ctors
        orElseOpt
          (firstSlotDisagreement held)
          (firstTypeDisagreement mctx.mcGraph fname held)
      _ => None

ctorsOfHead : ModuleCtx -> HeadKey -> Option (List String)
ctorsOfHead mctx hk = do
  tk <- ctorOracleKeyOf (Some hk)
  keys <- oGetCtors mctx.mcCells.matchOracle.value tk
  Some (map identityName keys)

-- A constructor that declares a field: [index] is the field's place in the
-- constructor's declaration-order field list, the index both emitters read, and
-- [record] the constructor's record.
data CtorFieldSlot = CtorFieldSlot {
  ctor : String,
  index : Int,
  record : RecordInfo,
}

-- Each constructor that declares `fname`.
ctorFieldSlots : ModuleCtx ->
  HeadKey ->
  String ->
  List String ->
  List CtorFieldSlot
ctorFieldSlots mctx hk fname ctors =
  filterMap (ctorFieldSlot mctx hk fname) ctors

ctorFieldSlot : ModuleCtx -> HeadKey -> String -> String -> Option CtorFieldSlot
ctorFieldSlot mctx hk fname k = do
  ri <- ctorRecordOfType mctx hk k
  map (i => CtorFieldSlot k i ri) (elemIndex fname (recordFieldNames ri))

firstSlotDisagreement : List CtorFieldSlot -> Option CtorFieldConflict
firstSlotDisagreement [] = None
firstSlotDisagreement ((CtorFieldSlot a i _) :: rest) =
  map ((b, j) => CtorSlotsDiffer a i b j) (slotOtherThan i rest)

slotOtherThan : Int -> List CtorFieldSlot -> Option (String, Int)
slotOtherThan i slots =
  findMap ((CtorFieldSlot b j _) => if j /= i then Some (b, j) else None) slots

-- The first constructor whose declared type for `fname` is not the first
-- constructor's.  Each constructor's record is registered over its OWN
-- parameter variables, so the other constructor's field type is restated over
-- the first's parameters before the two are compared; `data T a = A { x : a } |
-- B { x : a }` agrees.
firstTypeDisagreement : GraphCtx ->
  String ->
  List CtorFieldSlot ->
  Option CtorFieldConflict
firstTypeDisagreement _gctx _ [] = None
firstTypeDisagreement gctx fname ((CtorFieldSlot a _ ra) :: rest) = do
  ta <- omLookup fname (recordFieldMap ra)
  typeOtherThan gctx fname a ra ta rest

typeOtherThan : GraphCtx ->
  String ->
  String ->
  RecordInfo ->
  Mono ->
  List CtorFieldSlot ->
  Option CtorFieldConflict
typeOtherThan gctx fname a ra ta xs0 = go xs0
  where
    go [] = None
    go ((CtorFieldSlot b _ rb) :: rest) =
      match omLookup fname (recordFieldMap rb)
        Some tb =>
          let (MethodInstantiationSubst tsub esub asub) =
            paramRenaming
              (recordResultMono rb)
              (recordResultMono ra)
              (MethodInstantiationSubst [] [] [])
          let tbOverA = substMono gctx tsub esub asub tb
          if fieldTypeSame ta tbOverA then
            go rest
          else
            Some (CtorTypesDiffer a ta b tbOverA)
        None => go rest

-- Pairs each parameter of `from`'s head application with the argument at the
-- same position of `to`'s — a type, row or authority parameter, each into its
-- own substitution — so substituting restates a type written over `from`'s
-- parameters over `to`'s.
paramRenaming : Mono ->
  Mono ->
  MethodInstantiationSubst ->
  MethodInstantiationSubst
paramRenaming from to acc = match normalize from
  TApp f1 a1 => match normalize to
    TApp f2 a2 => paramRenaming f1 f2 (renameParam (normalize a1) a2 acc)
    _ => acc
  _ => acc

renameParam : Mono ->
  Mono ->
  MethodInstantiationSubst ->
  MethodInstantiationSubst
renameParam (TVar c) to acc =
  { acc | misTypeSubst = (tyvarId c, to) :: acc.misTypeSubst }
renameParam (TEff (EffRow [] (Some e1))) (TEff (EffRow [] (Some e2))) acc =
  { acc | misEffectSubst = (effvarId e1, e2) :: acc.misEffectSubst }
renameParam (TAuth (AVar q1)) (TAuth q2) acc =
  { acc | misAuthSubst = (authvarId q1, q2) :: acc.misAuthSubst }
renameParam _ _ acc = acc

-- One declared type, read the way a field's value is used: the same shape,
-- the same declarations and variables (`monoSameGiven` at the leaves), and the
-- same effect rows and authorities, since a function field read at another
-- constructor's row performs effects its type does not show.  A type with no
-- qualifier is the type at its domain's top, so a qualifier on one side only is
-- the same type when it is that top.
fieldTypeSame : Mono -> Mono -> Bool
fieldTypeSame x y = match (normalize x, normalize y)
  (TFun a1 r1 b1, TFun a2 r2 b2) =>
    fieldTypeSame a1 a2 && rowSame r1 r2 && fieldTypeSame b1 b2
  (TApp a1 b1, TApp a2 b2) => fieldTypeSame a1 a2 && fieldTypeSame b1 b2
  (TEff r1, TEff r2) => rowSame r1 r2
  (TQual t1 q1, TQual t2 q2) => fieldTypeSame t1 t2 && authSame q1 q2
  (TAuth q1, TAuth q2) => authSame q1 q2
  (TFun _ _ _, _) => False
  (TApp _ _, _) => False
  (TEff _, _) => False
  (TAuth _, _) => False
  (TQual t1 q1, b) => authIsTop q1 && fieldTypeSame t1 b
  (a, TQual t2 q2) => authIsTop q2 && fieldTypeSame a t2
  (a, b) => monoSameGiven a b

pushCtorFieldConflict : ModuleCtx ->
  String ->
  String ->
  CtorFieldConflict ->
  Unit
pushCtorFieldConflict mctx fname tname (CtorWithholds sib) =
  pushTypeError mctx TFieldNotInAllCtors (fieldNotInAllCtorsMsg fname tname sib)
pushCtorFieldConflict mctx fname tname (CtorSlotsDiffer a i b j) =
  pushTypeError
    mctx
    TFieldPositionDiffers
    (fieldPositionDiffersMsg fname tname (a, i) (b, j))
pushCtorFieldConflict mctx fname tname (CtorTypesDiffer a ta b tb) =
  pushTypeError
    mctx
    TFieldTypeDiffers
    (fieldTypeDiffersMsg fname tname a ta b tb)

-- ── #3727/#3726: `{ v | f = e }` on a type with more than one constructor ──
--
-- Both emitters rebuild an update as the constructor the typechecker selected,
-- copying the other fields by that constructor's layout; the receiver's own tag
-- is never read.  When the receiver's type has two or more constructors, a value
-- built by any other one comes back as the selected constructor, whatever the
-- field offsets.  `Con { v | f = e }` names the constructor and is not this path.
-- Same cascade guard as `fieldSelectionWellTyped`: only a receiver that really is
-- a value of the selected record's type is asked about.
export
recordUpdateWellTyped : ModuleCtx ->
  Mono ->
  String ->
  RecordInfo ->
  String ->
  Unit
recordUpdateWellTyped mctx bt rname ri fn = match headTyconMono bt
  None => ()
  Some hk =>
    if Some hk
      == headTyconMono (recordResultMono ri) then match ctorsOfHead mctx hk
      Some (ctors@(_ :: _ :: _)) =>
        pushTypeError
          mctx
          TUpdateMultiCtor
          (updateMultiCtorMsg
            fn
            (optionOr rname (headTyconNameMono bt))
            rname
            (filterList (/= fn) (recordFieldNames ri))
            ctors)
      _ => ()

-- `C { base | … }` copies a `C`, so [base] must be known to hold one: its type
-- has no other constructor, or it is a name an as-pattern bound over a pattern
-- of `C` (`x@(C ..)`).  Nothing else that could be worked out about [base] is
-- accepted.  [loc] is where [base] stands, and [name] the name it was written
-- as, where it is one.
export
variantUpdateBase : TcEnv ->
  Option Loc ->
  Option String ->
  String ->
  TyConOrigin ->
  RecordInfo ->
  Expr ->
  List FieldAssign ->
  Unit
variantUpdateBase env loc name cname origin ri base fields =
  let mctx = env.teDyn.dcModule
  let result = recordResultMono ri
  match headTyconMono result
    None => ()
    Some hk => match ctorsOfHead mctx hk
      Some (ctors@(_ :: _ :: _)) =>
        let built = builtCtor env (stripLocE base)
        let wanted = mkIdent NsCtor origin cname
        if isSome wanted && built == wanted then
          ()
        else match (name, built)
          (Some x, Some (ctor@(Ident _ _ other))) =>
            pushTypeErrorAt
              mctx
              TVariantUpdateBase
              loc
              (variantUpdateOtherCtorMsg x cname other (identModule ctor))
          _ =>
            pushTypeErrorHelpFixAt
              mctx
              TVariantUpdateBase
              loc
              (variantUpdateBaseMsg
                name
                cname
                (optionOr cname (headTyconNameMono result))
                ctors)
              (variantUpdateBaseHelp name cname (firstFieldName fields))
              None
      _ => ()

-- The constructor an as-pattern says built the value [base] names.  A stamped
-- occurrence names its binder, and the binding in scope must be that binder's.
builtCtor : TcEnv -> Expr -> Option Ident
builtCtor env (ERef x (Local binder)) = match lookupBuiltBy env x
  Some (bound, ctor) if bound == binder => Some ctor
  _ => None
builtCtor env (EVar x) = map snd (lookupBuiltBy env x)
builtCtor _ _ = None

-- field_owners: every registry KEY whose RecordInfo declares `fname`,
-- sorted + deduped.  For a plain record the key is its type name; for a
-- named-field variant it's the constructor name, whose
-- field_owners maps to the record's type name and the variant's con_name.
-- The field→owners multimap (fieldOwnersRef) already holds exactly this set of
-- keys, maintained at registration; `sortUniqS` fixes the order a diagnostic
-- lists them in.
--
-- #1597: the list is then cut to the module's reach, by spelling
-- (`fieldOwnerReachFilter`) and then by declaration (`fieldOwnerDeclares`).  This
-- is the one reader of the field→owners multimap that decides acceptance.
fieldOwnerNames : ModuleCtx -> String -> List String
fieldOwnerNames mctx fname =
  filterList
    (fieldOwnerDeclares mctx fname)
    (fieldOwnerReachFilter
      mctx
      (sortUniqS
        (optionOr [] (omLookup fname mctx.mcCells.fieldOwnersRef.value))))

-- An owner key is a spelling, and `fieldOwnerReachFilter` knows the modules of a
-- spelling, not of a field: a key passes it when the module reaches a type of
-- that spelling, though the declaration with the field be one it has no import
-- path to.  The key is an owner here only by a declaration in reach that declares
-- the field.
fieldOwnerDeclares : ModuleCtx -> String -> String -> Bool
fieldOwnerDeclares mctx fname k =
  any (fieldDeclReachable mctx) (keyFieldDecls mctx fname k)

-- #1597: an owner the reading module has no import path to has no vote, for a
-- field or against one.  It can give a receiver no value of its type, and a
-- module's check may not turn on what else the program loads: a vote of an
-- unreached owner made a module with an unsigned `r.f` pass or fail by the
-- modules checked before it.  Two things are kept:
--   1. An owner key the index does not know.  Locally minted keys (mangled
--      re-registrations, `where`-scoped records) have no `deOwnerModules` row.
--   2. Every owner, when the module has no reach row at all (`deReach` misses:
--      the flat driver, where `buildDeclEnvs` never ran).  Nothing is known
--      there, so nothing is filtered.
fieldOwnerReachFilter : ModuleCtx -> List String -> List String
fieldOwnerReachFilter mctx owners =
  if omSize mctx.mcCells.fieldOwnerReachRef.value == 0 then
    owners
  else
    filterList (fieldOwnerReachable mctx) owners

fieldOwnerReachable : ModuleCtx -> String -> Bool
fieldOwnerReachable mctx key =
  match omLookup key mctx.mcCells.fieldOwnerModulesRef.value
    None => True
    Some mids => fieldOwnerAnyReachable mctx mids

fieldOwnerAnyReachable : ModuleCtx -> List String -> Bool
fieldOwnerAnyReachable mctx owners =
  anyList (m => omHasKey m mctx.mcCells.fieldOwnerReachRef.value) owners

-- Resolve the record (name + info) that owns `fname` for a receiver of type `te`
-- (normalized).
-- (a) receiver head tycon is a known record → that record;
-- (b) receiver is an undetermined var → 0 owners = unknown field, 1 = that one,
--     >1 = ambiguous (push AmbiguousField, return None);
-- (c) receiver is a concrete type that is no record of its own name → the
--     declaration of the field in that type, or unknown field if it has none.
-- On error it pushes the matching type error and returns None.
--
-- Arm (a) does not ask a spelling question, and that is why it alone calls
-- `lookupRecordForReceiver` INSTEAD OF `lookupRecordByName` — see that function.
export
resolveFieldRecord : ModuleCtx -> Mono -> String -> Option (String, RecordInfo)
resolveFieldRecord mctx te fname = match headTyconNameMono te
  Some r => match lookupRecordForReceiver mctx te r
    Some ri => Some (r, ri)
    None =>
      if fieldsHiddenHere mctx (receiverTypeWord te r) r then
        pushTypeError mctx TAbstractField (abstractFieldMsg r fname)
        None
      else
        resolveFieldByOwners mctx te fname
  None => resolveFieldByOwners mctx te fname

-- Whether [r], whose type word is [word], is exported abstractly by another
-- module.  An abstract export hides the fields from importers, not from the
-- module that declares the type.
fieldsHiddenHere : ModuleCtx -> String -> String -> Bool
fieldsHiddenHere mctx word r =
  omHasKey word mctx.mcGraph.abstractRecordTypesRef.value
    && word /= typeTagOf (OriginModule mctx.mcCells.currentModuleRef.value) r

-- `recordPopRef` answers two questions (docs/spec/DICT-SEMANTICS.md §8 I4,
-- qualification 2):
--
--   * which declaration does a `Cfg` written in this module's source denote?
--     `inferPatRec`, `inferRecordCreate` and `inferVariantUpdate` ask it with the
--     declaring module resolve stamped on the occurrence (`lookupHeadRecord`);
--   * which `RecordInfo` describes a receiver whose type is already inferred?
--     Nothing the module spelled is an input: `mkZ.beta` is decided by the type
--     of `mkZ`, whose identity selects among the rows under the spelling.
--
-- `lookupRecordByName` is reached only by a miss, never by two candidates both
-- matching: the receiver's head carries no identity (an unresolved program), or
-- its key holds no declaration of that type (the receiver's head is the type of a
-- named-field variant, `data T = | Cfg { … }`, which the field-owner path answers).
lookupRecordForReceiver : ModuleCtx -> Mono -> String -> Option RecordInfo
lookupRecordForReceiver mctx te r = match recordForReceiverIdent mctx te r
  Some ri => Some ri
  None => do
    ri <- lookupRecordByName mctx r
    if recordOfOtherType te ri then None else Some ri

-- The floor answers by the record's NAME, and a program's own type may share a
-- prelude record's name (#3465: a program's `RField` beside the prelude's).  A
-- receiver whose type carries an identity is never given a record of a
-- different type; it falls to the field-owner path, which finds its own.  With
-- no identity on either side (the flat path) the floor stands.
recordOfOtherType : Mono -> RecordInfo -> Bool
recordOfOtherType te (RecordInfo _ _ res _ _) = match (
  receiverTypeIdent te,
  receiverTypeIdent res,
)
  (Some (Ident _ wo wn), Some (Ident _ ro rn)) => not (wn == rn && wo == ro)
  _ => False

-- The identity half.  `recordPopRef`'s rows are indexed by the constructor's
-- spelling, and the receiver's identity selects among them.
--
-- The cheap lookup runs first, deliberately.  This is on the path of EVERY
-- `.field` access whose receiver head is a known record — not only the colliding
-- ones — so the ordering is a cost decision, not a style one: `omLookup`
-- allocates nothing, while `receiverTypeIdent` mints a `HeadKey` (and, inside it,
-- an `Ident`).  A key with no companion row therefore pays one map lookup and
-- allocates nothing at all.  Do not "simplify" by projecting the head first.
recordForReceiverIdent : ModuleCtx -> Mono -> String -> Option RecordInfo
recordForReceiverIdent mctx te r = do
  cs <- omLookup r (spRows mctx.mcCells.recordPopRef.value)
  do
    ident <- receiverTypeIdent te
    recordCandForType ident cs

-- ROUTED THROUGH `headTyconMono`, NOT A FRESH `Mono.TCon` PATTERN.  Reading
-- the origin field directly here would add a second site to the `Mono.TCon`
-- origin-read ratchet in `test/typecheck_compiler_source.sh` and duplicate the
-- head-node classification `headTyconMono`/`headTyconNameMono` owe each other.
-- `headKeyIdent` (`types/registry.mdk`) is the accessor; its `None` collapses
-- "rigid" and "no module id yet" because at a ROW lookup both mean the same
-- thing — the derivation is written at that function.
-- The receiver's type word (`headKeyTag`), else its bare head name.
receiverTypeWord : Mono -> String -> String
receiverTypeWord te r = match headTyconMono te
  Some hk => headKeyTag hk
  None => r

receiverTypeIdent : Mono -> Option Ident
receiverTypeIdent te = do
  hk <- headTyconMono te
  headKeyIdent hk

recordCandForType : Ident ->
  List (Ident, String, RecordInfo) ->
  Option RecordInfo
recordCandForType want cands =
  findMap
    ((ci, tyName, ri) =>
      if recordCandIsType want ci tyName then Some ri else None)
    cands

-- Is candidate `ci` (stored under its CONSTRUCTOR identity, beside the name of
-- the TYPE it builds) the declaration the receiver identity `want` names?
--
-- A candidate carries `Ident NsCtor o cn` plus `tyName`, because that is what
-- `insertRecordRow` has in hand; the receiver's head names the TYPE, so the
-- comparison is `(owning type name, declaring module)`.  `o` is the same
-- `dataOrigin` `registerRecordInfoKeyed` put in the record's result type, which
-- is what `headTyconMono` projects back out of a value of that record — so this
-- compares the two ends of one declaration.
--
-- Retraction (#1381 round-2 review, finding 1).  The two conjuncts are not
-- separately measured, and the type-name one cannot be — by any fixture that
-- asserts a VALUE or an ACCEPTANCE.  An earlier version of this comment claimed
-- "each conjunct is measured, by a different fixture, and neither is measured by
-- the other's"; the counterfactual that would have shown it false is the one
-- that was never run.  What IS measured, by a separate cold rebuild each:
--   * drop `cio == wio` (type name only) → `record_receiver_ident_named_vs_held/`
--     goes RED; `…_value_only/` and `…_bystander/` stay GREEN.  So the
--     DECLARING-MODULE conjunct is load-bearing and is measured.
--   * drop BOTH (first candidate wins) → `…_bystander/` goes RED at `mkP.px`.
--   * drop `tyName == wname` (module only) → nothing in the tree goes red.  All
--     52 `diff_compiler_llvm_modules` cells pass, `make check-self` is clean, and
--     five purpose-built probes with ≥2 differently-ordered fields (so a wrong
--     pick is observable rather than index-0-invisible) print the hand-derived
--     value on the EXECUTED native binary.
--   * stub the whole selection to `None` → both drain fixtures RED, bystander
--     GREEN (which is what makes it a bystander and not a second drain).
--
-- Why no fixture can discriminate it — the derivation, so the next reader does
-- not re-run the rebuild.  The caller looks the candidate list up under
-- `r = headTyconNameMono te`, while `wname` comes from `headTyconMono te` →
-- `headKeyOfCon o n` → `Ident NsType o n`: the SAME `n`.  So `wname == r == the
-- outer key`, always, and `tyName == wname` reduces to "this candidate's owning
-- type name equals the registry key it is filed under" — i.e. "this candidate is
-- a plain record, not a named-field variant of a differently-named type".  When
-- the two conjuncts disagree the candidate is `(M, tyName = Y)` under key `r`
-- with `Y /= r` while the receiver's head is `(M, r)`; that candidate's result
-- head is `(M, Y)`, which can never unify with `(M, r)`.  And the floor
-- `lookupRecordByName r` can only return a record whose CONSTRUCTOR is `r`,
-- which is likewise never the receiver's own record.  Both arms reject.  So the
-- conjunct can change neither an accepted program's value nor accept vs reject.
--
-- It is observable in diagnostic text, in exactly one shape, and there it makes
-- the message worse.  Measured: `amod` declaring BOTH `data Tag = TA | TB` and
-- `data Box = | Tag { bx : Int }`, zmod declaring `data Tag = { tx : Int }`,
-- receiver `aTag : amod.Tag`, access `aTag.bx`.  Exit 1 either way.  With both
-- conjuncts: `Type mismatch: Tag vs Tag — … 'amod' … 'zmod'` plus a spurious
-- `Field 'bx' does not belong to record 'Tag'`.  With the module conjunct alone:
-- one `Type mismatch: Tag vs Box`, naming the record actually selected.  No
-- fixture pins this, deliberately — a golden here would enshrine the worse
-- message as the expected one.
--
-- So why keep it.  Deleting it moves the whole correctness of the selector onto
-- "a module contributes at most one candidate per registry key", which is true
-- only because two constructors of one name in one module is a `Duplicate
-- constructor` error — a property enforced by a DIFFERENT subsystem and asserted
-- nowhere near here.  Keeping the conjunct costs one monomorphic string compare
-- and keeps the comparison a direct expression of the question being asked.  It
-- is belt-and-braces, and this comment says so instead of claiming a measurement.
--
-- Name first, and monomorphic — the discipline `tabKeyEq` states at its own
-- definition and `compiler/AGENTS.md` states for hot helpers.  It also allocates
-- nothing, which is why the candidate identity is compared component-wise rather
-- than rebuilt as an `Ident NsType …` and `==`-ed: this runs per candidate, per
-- field access.
--
-- This is stricter than `unify`'s head test, and the direction is the point.
-- `sameTyConHead` (`frontend/ast.mdk`) lets an ABSENT origin match anything,
-- because it answers an ACCEPTANCE question where a false reject refuses a valid
-- program.  This answers a LOOKUP, where a false hit is silent wrongness — so
-- absence must never match, and it cannot: `headKeyIdent` yields no `Ident` for
-- an unstamped head, and this function is not reached.  That inversion is the
-- same one `ifaceIdMatches` and `sameTyConHead` document at each other.
recordCandIsType : Ident -> Ident -> String -> Bool
recordCandIsType (Ident _ wio wname) (Ident _ cio _) tyName =
  tyName == wname && cio == wio

-- Does this candidate's `RecordInfo` describe the declaration the RECEIVER's head
-- names?  `rk` is the receiver's key, projected once by the caller rather than per
-- candidate; `headTyconMono` produces both sides rather than a bespoke match, so
-- no new origin-binding `Mono.TCon` pattern enters the set
-- `test/typecheck_compiler_source.sh` pins.
--
-- The equality is `HeadKey`'s DERIVED one, and that is the fail-safe: `HeadKey`
-- embeds `TabKey`, whose `TkIdent`/`TkBare` split `types/registry.mdk` defines so a
-- key with identity can never equal one without.  So a receiver whose head was never
-- stamped matches ZERO candidates — not "the first one" — and the caller falls back
-- to today's ladder unchanged.  An absent identity therefore decides nothing, which
-- is the same absence-makes-no-claim rule `sameTyConHead` owns one layer down.
recordCandIsReceiverDecl : Option HeadKey -> (String, RecordInfo) -> Bool
recordCandIsReceiverDecl rk (_, ri) = rk == headTyconMono (recordResultMono ri)

resolveFieldByOwners : ModuleCtx ->
  Mono ->
  String ->
  Option (String, RecordInfo)
resolveFieldByOwners mctx te fname =
  let owners = fieldOwnerNames mctx fname
  match ownerDeclOfReceiver mctx te fname owners
    Some pair => Some pair
    None => match owners
      [] =>
        pushUndeclaredField mctx fname (normalize te)
        None
      _ => match normalize te
        TVar _ => resolveFieldUnknownReceiver mctx fname owners
        _ => resolveFieldOwnersNarrowed mctx te fname owners

-- `xs.map f` on a value that is no record is a method call of another language.
-- `f . g` on a function leaves what `f` was to be used at unsaid, and the refusal
-- of the field covers that.
pushUndeclaredField : ModuleCtx -> String -> Mono -> Unit
pushUndeclaredField mctx fname te =
  let msg = noOwnerFieldMsg mctx fname te
  match te
    TFun _ _ _ =>
      pushTypeError mctx TUnknownField msg
      poisonMismatchVars mctx te te
    TVar _ => match suggestFieldInReach mctx fname
      None => pushTypeError mctx TUnknownField msg
      Some sug =>
        pushTypeErrorHelp mctx TUnknownField msg "did you mean `\{sug}`?"
    _ => pushTypeErrorHelp mctx TUnknownField msg (noMethodsHelp fname)

-- The field nearest to [fname] among those of every record in reach, for a receiver
-- whose type is not known.  The names are many, so a short one allows fewer slips.
suggestFieldInReach : ModuleCtx -> String -> Option String
suggestFieldInReach mctx fname
  | stringLength fname < 3 = None
  | otherwise =
    let limit = min 2 (max 1 (stringLength fname / 3))
    omKeys mctx.mcCells.fieldOwnersRef.value
      |> filterList (f => isSome (typoWithin limit fname f))
      |> filterList (f => not (isEmpty (fieldOwnerNames mctx f)))
      |> (near => map fst (bestFieldCandidate fname limit near None))

noOwnerFieldMsg : ModuleCtx -> String -> Mono -> String
noOwnerFieldMsg mctx fname (te@(TFun _ _ _)) =
  fieldOfFunctionMsg fname (ppTypeHere mctx te)
noOwnerFieldMsg mctx fname te = undeclaredFieldMsg fname (knownReceiver mctx te)

-- The receiver's type as a diagnostic names it, or None while it is still a
-- variable and so says nothing a reader can use.
knownReceiver : ModuleCtx -> Mono -> Option String
knownReceiver _ (TVar _) = None
knownReceiver mctx te = Some (ppTypeHere mctx te)

-- Whether `.fname` on a receiver of type [te] waits for that type: the receiver
-- is still a variable and more than one record type declares the field, which
-- `resolveFieldUnknownReceiver` could only report as ambiguous.  A later
-- argument of the same application usually fixes the receiver
-- (`map (r => r.f) rows`), so the read is held for it (`holdFieldRead`).
export
fieldReadWaits : ModuleCtx -> Mono -> String -> Bool
fieldReadWaits mctx (TVar _) fname =
  let owners = fieldOwnerNames mctx fname
  match visibleFieldDecls mctx fname owners
    [_] => False
    [] => listLen owners > 1
    _ => True
fieldReadWaits _ _ _ = False

-- Whether `.value` on a receiver of type [te] waits for that type: the
-- receiver is still a variable and some record in reach declares a field
-- `value`, so the read may yet be that field and not the `Ref` read.
export
valueReadWaits : ModuleCtx -> Mono -> Bool
valueReadWaits mctx (TVar _) = match fieldOwnerNames mctx "value"
  [] => False
  _ => True
valueReadWaits _ _ = False

-- Whether [te] is a type one of whose constructors declares a field [fname]:
-- its head is the head of a declaration in reach that declares the field.  The
-- comparison is `recordCandIsReceiverDecl`'s, on identity, so a receiver that
-- only shares a declaration's spelling is not one.
export
receiverDeclaresField : ModuleCtx -> Mono -> String -> Bool
receiverDeclaresField mctx te fname = match fieldOwnerNames mctx fname
  [] => False
  owners => match headTyconMono te
    None => False
    rk =>
      any (recordCandIsReceiverDecl rk) (visibleFieldDecls mctx fname owners)

-- An unannotated receiver says nothing about its type, so the candidates are the
-- record declarations visible here that declare `fname`.  An owner key is a
-- spelling several modules may declare, so each key is expanded to every
-- declaration filed under it, and a declaration that does not declare `fname` is
-- dropped.
--
-- The constructors of one type count once: the selection is a TYPE question, and
-- `fieldSelectionWellTyped` decides afterwards whether that type's constructors
-- agree about the field's slot.  Two types left is an ambiguity, reported at the
-- access.  Every owner key has a candidate (`fieldOwnerDeclares`), so none at all
-- is no owner.
resolveFieldUnknownReceiver : ModuleCtx ->
  String ->
  List String ->
  Option (String, RecordInfo)
resolveFieldUnknownReceiver mctx fname owners =
  match visibleFieldDecls mctx fname owners
    [pair] => Some pair
    [] => refuseUnknownField mctx (undeclaredFieldMsg fname None)
    cands =>
      pushTypeError
        mctx
        TAmbiguousField
        (ambiguousFieldDeclsMsg
          mctx.mcCells.currentModuleRef.value
          fname
          owners
          cands)
      None

-- The declarations under the owner keys that declare `fname`, reachable from this
-- module, one per type.
visibleFieldDecls : ModuleCtx ->
  String ->
  List String ->
  List (String, RecordInfo)
visibleFieldDecls mctx fname owners =
  dedupBy
    fieldDeclTypeKey
    (fieldDeclReachFilter mctx (flatMap (keyFieldDecls mctx fname) owners))

keyFieldDecls : ModuleCtx -> String -> String -> List (String, RecordInfo)
keyFieldDecls mctx fname k =
  filterList (c => omHasKey fname (recordFieldMap (snd c))) (declsKeyed mctx k)

-- The declarations filed under the owner key [k], each paired with it: one per
-- declaring module, or the one an unresolved program declares.
declsKeyed : ModuleCtx -> String -> List (String, RecordInfo)
declsKeyed mctx k = match spCandsOf k mctx.mcCells.recordPopRef.value
  [] => toList (pairRecordByName mctx k)
  cands => map (c => (k, recordCandInfo c)) cands

-- `fieldOwnerReachFilter` over declarations: one whose module is unknown is
-- kept, and so is every one when the module has no reach row
-- (`fieldDeclReachable`).
fieldDeclReachFilter : ModuleCtx ->
  List (String, RecordInfo) ->
  List (String, RecordInfo)
fieldDeclReachFilter mctx cands = filterList (fieldDeclReachable mctx) cands

fieldDeclReachable : ModuleCtx -> (String, RecordInfo) -> Bool
fieldDeclReachable mctx (_, ri) = match recordOwnerModule ri
  None => True
  Some mid =>
    let reach = mctx.mcCells.fieldOwnerReachRef.value
    omSize reach == 0 || omHasKey mid reach

-- The declaring type's tag, so two named-field constructors of one type collapse.
fieldDeclTypeKey : (String, RecordInfo) -> String
fieldDeclTypeKey (k, ri) = match headTyconMono (recordResultMono ri)
  Some hk => headKeyTag hk
  None => k

-- #1383: a concrete receiver's field is answered by the receiver's own
-- declaration.  A named-field variant (`data Holder = | Plain { hx }`) can share
-- its key with another module's record (`data Plain = { px }`); `recordPopRef`
-- keeps a row for each, and the receiver's `(declaring module, type name)` picks
-- among them.
--
-- The answer is `(k, ri)` with `ri` read from the row filed under `k`,
-- so the stamp `stampedRecordHead k ri` names the selected declaration's own
-- module: the emitters apply that declaration's layout.
--
-- An owner key is a constructor's spelling, so the receiver's type may have a
-- constructor under it that lacks the field; that one is no match.  The matches are
-- collapsed by declaring type (`fieldDeclTypeKey`): every match
-- is a constructor of the receiver's one type, so two owner keys naming two of its
-- constructors are one answer, and `fieldSelectionWellTyped` decides afterwards
-- whether they agree about the field's slot.
--
-- Declines (answers `None`, so the ladder runs unchanged) when the receiver
-- carries no identity, when no owner key holds the receiver's declaration, or when
-- a sibling constructor of the receiver's type withholds the field.  The sibling
-- case is the multi-`ConNamed`-variant shape `fieldSelectionWellTyped` judges: the
-- receiver's type does not say which layout applies.
ownerDeclOfReceiver : ModuleCtx ->
  Mono ->
  String ->
  List String ->
  Option (String, RecordInfo)
ownerDeclOfReceiver _mctx _ _ [] = None
ownerDeclOfReceiver mctx te fname owners = do
  ident <- receiverTypeIdent te
  let declaring =
    filterList
      ((_, ri) => omHasKey fname (recordFieldMap ri))
      (ownerDeclMatches mctx ident owners)
  match dedupBy fieldDeclTypeKey declaring
    [(k, ri)] =>
      if narrowingBlockedByCtorSibling mctx (headTyconMono te) fname k then
        None
      else
        Some (k, ri)
    _ => None

-- Every owner key whose rows hold the declaration `ident` names, with
-- that row's `RecordInfo`.
ownerDeclMatches : ModuleCtx ->
  Ident ->
  List String ->
  List (String, RecordInfo)
ownerDeclMatches mctx ident owners = go owners
  where
    go [] = []
    go (k :: rest) = match omLookup k (spRows mctx.mcCells.recordPopRef.value)
      None => go rest
      Some cs => match recordCandForType ident cs
        None => go rest
        Some ri => (k, ri) :: go rest

-- ── #1216 / #1382: the multi-owner arm stops answering by sort order ──────────
-- `sortUniqS` makes `head owners` a MODULE-NAME SORT, so before this the concrete
-- arm decided which record a `.field` access means by the alphabetical order of the
-- declaring modules — measured on the emit path as `CFieldAccess (CVar
-- "zwrap__mkZ") "a" "awrap__Cfg"`: zwrap's value, awrap's record, applied
-- faithfully by the backend.
--
-- The narrowing asks the one question the bare key cannot: which DECLARATION does
-- the receiver's own head name?  It ADOPTS `recordCandIsReceiverDecl` — the same
-- comparator the receiver-declaration lookups share — so both sides go
-- through `headTyconMono` and the comparison is on `HeadKey`, not on the string
-- every candidate here spells identically by construction.
--
-- What this answers, and what it does not:
--   * A receiver whose head carries no identity equals no candidate that has one, and the
--     access is then answered as if this had not asked.
--   * Two bare keys that name one type are equal, so this selects also in a program
--     checked without a loader (`test/construct_fixtures/record_owner_narrowing_flat.mdk`).
--   * One surviving candidate is a selection, and not proof that the receiver's
--     constructor holds the field: a type of several record constructors has one
--     `RecordInfo` for each, and all of them compare equal to the receiver's type.  So
--     `(Oth …).x` of `data T = Zed { x } | Oth { y }` lands on `Zed` here, and
--     `fieldSelectionWellTyped` refuses it.
--
-- Only declarations of the field are candidates, and the survivors are collapsed by
-- declaring type (`fieldDeclTypeKey`, as in the unannotated-receiver path): the
-- named-field constructors of the receiver's type are one candidate, and
-- `fieldSelectionWellTyped` decides afterwards whether they agree about the field's
-- slot and type.  Left uncollapsed, two constructors of one type are two survivors;
-- collapsed with a constructor that lacks the field, the survivor could be that one.
--
-- One mint of the receiver's key for the whole filter, not one per candidate, for the
-- reason `types/registry.mdk` gives against re-minting a `TabKey` per lookup
-- (`tabKeyOf` → `mkIdent` → `identOriginOf` allocates on the way).
resolveFieldOwnersNarrowed : ModuleCtx ->
  Mono ->
  String ->
  List String ->
  Option (String, RecordInfo)
resolveFieldOwnersNarrowed mctx te fname owners =
  let rk = headTyconMono te
  let declaring = flatMap (keyFieldDecls mctx fname) owners
  let own =
    dedupBy
      fieldDeclTypeKey
      (filterList (recordCandIsReceiverDecl rk) declaring)
  match own
    [pair] => Some pair
    _ => match te
      TFun _ _ _ =>
        let refused =
          refuseUnknownField
            mctx
            (fieldOfFunctionMsg fname (ppTypeHere mctx te))
        poisonMismatchVars mctx te te
        refused
      _ if isSome rk => match find (sameSpelledRecord te) declaring
        Some pair => Some pair
        None =>
          refuseUnknownField mctx (unknownFieldMsg fname (ppTypeHere mctx te))
      _ => head (fieldDeclReachFilter mctx declaring)

-- Whether the record's type is another type of [te]'s spelling.  Selecting it
-- leaves the refusal to the mismatch, which names the module of each; "no field"
-- would name a type whose declaration here has the field.
sameSpelledRecord : Mono -> (String, RecordInfo) -> Bool
sameSpelledRecord te (_, ri) =
  headTyconNameMono te == headTyconNameMono (recordResultMono ri)

refuseUnknownField : ModuleCtx -> String -> Option (String, RecordInfo)
refuseUnknownField mctx msg =
  pushTypeError mctx TUnknownField msg
  None

-- Is there ANOTHER registered named-field constructor sharing the survivor's
-- RESULT head that does NOT declare `fname`?  That is precisely the
-- multi-`ConNamed`-variant shape whose layout the receiver's type underdetermines.
-- A record re-registered under a second key is excluded by construction: it
-- declares `fname` too, so it fails the withholds test (and it would already be a
-- second survivor, since `fieldOwnersRef` is written in lockstep with
-- `recordPopRef` by `registerRecordInfoKeyed`).
-- Cost: one pass over the record registry, taken ONLY when the filter produced a
-- singleton — i.e. in the give-up arm of a multi-owner field access, never on the
-- exact-hit path.
narrowingBlockedByCtorSibling : ModuleCtx ->
  Option HeadKey ->
  String ->
  String ->
  Bool
narrowingBlockedByCtorSibling mctx rk fname survivorKey =
  isSome (ctorSiblingWithholdingName mctx rk fname survivorKey)

-- The same walk, answering with the offending key rather than a bare `Bool` — #1468's
-- diagnostic has to NAME the constructor, and the Bool above is now `isSome` of this
-- so the two callers cannot drift about what "a sibling withholds it" means.
--
-- #1468: the candidate list is the FULL constructor list of the receiver's type, from
-- the compiler's own ctor oracle (`matchOracle`'s `typeCtors`, built from every
-- `Variant` of every `data` decl regardless of shape) via `oGetCtors`, keyed by
-- `TabKey` and reachable from `rk : Option HeadKey` through `ctorOracleKeyOf`.
-- `recordPopRef` is no source: `registerRecordInfoKeyed` populates it only for
-- `ConNamed` variants, so a positional (`ConPos`) or nullary sibling of the same type
-- could never be found "withholding" the field.
ctorSiblingWithholdingName : ModuleCtx ->
  Option HeadKey ->
  String ->
  String ->
  Option String
ctorSiblingWithholdingName _mctx None _ _ = None
ctorSiblingWithholdingName mctx (Some hk) fname survivorKey = do
  ctors <- ctorsOfHead mctx hk
  firstCtorSiblingWithholding mctx hk fname survivorKey ctors

-- The reader's key mint for `matchOracle`'s `typeCtors`, and it is **not**
-- `headTabOf`.  `typeCtors` is keyed by DECLARATION IDENTITY (`frontend/exhaust.mdk`,
-- oracle-identity leaf L1): its rows are minted `tabKeyOf NsType <that decl's own
-- dataOrigin> <tyname>`, so a module-stamped `data T` writes a `TkIdent` row.
-- `headTabOf` goes through `dispHeadTab hk = TkBare NsType (headKeyTag hk)`, which
-- flattens EVERY head to `TkBare` because the dispatch head-buckets are keyed by
-- dispatch word.  `tabKeyEq` never equates a `TkBare` lookup with a `TkIdent`
-- row, so keying this table through `headTabOf` would miss on every module-stamped
-- type, and both `None` arms of `ctorSiblingWithholdingName` fail OPEN (the narrowing is
-- trusted and the singleton survivor accepted).  A single-file program hides the miss:
-- unstamped decls mint `TkBare` too, so the wrong mint agrees by accident; the
-- pin is the cross-module fixture
-- `test/analyze_project_fixtures/record_ctor_sibling_blocks_narrowing/main_rejects.mdk`
-- (`T-FIELD-NOT-IN-ALL-CTORS`).
--
-- The mint below is `matchCol0Type`'s, the other `oGetCtors` reader in this file, minus
-- the arms it needs only because it starts from a `Mono`: keep `HkDecl`'s own `TabKey`,
-- and refuse to key a rigid head at all.  §8 I6.1: a type PARAMETER is not a
-- declaration; `matchCol0Type`'s `TkBare NsType n` for that case is a key no writer can
-- have filled, so `None` here is the same miss without minting a forgery to reach it.
ctorOracleKeyOf : Option HeadKey -> Option TabKey
ctorOracleKeyOf None = None
ctorOracleKeyOf (Some hk) = headKeyDecl hk

firstCtorSiblingWithholding : ModuleCtx ->
  HeadKey ->
  String ->
  String ->
  List String ->
  Option String
firstCtorSiblingWithholding mctx hk fname skey xs0 = go xs0
  where
    go [] = None
    go (k :: rest)
      | k == skey = go rest
      | ctorSiblingWithholds mctx hk fname k = Some k
      | otherwise = go rest

-- `oGetCtors` already scopes the candidate list to the receiver's own type
-- (via the `TabKey` lookup above), so this does not re-check the
-- head itself — only whether THIS constructor declares `fname`.  A name with
-- no `RecordInfo` of this type is a positional or nullary constructor: it
-- declares no named field, so it unconditionally withholds `fname`.
ctorSiblingWithholds : ModuleCtx -> HeadKey -> String -> String -> Bool
ctorSiblingWithholds mctx hk fname k = match ctorRecordOfType mctx hk k
  Some ri => isNone (omLookup fname (recordFieldMap ri))
  None => True

-- The `RecordInfo` constructor `k` of the type `hk` declares.  `k` is a
-- spelling, so the row is selected by the type's identity; an unresolved type
-- has none, and the latest `k` is accepted only when its result head is `hk`.
ctorRecordOfType : ModuleCtx -> HeadKey -> String -> Option RecordInfo
ctorRecordOfType mctx hk k = match ctorRecordFromCompanion mctx hk k
  Some ri => Some ri
  None => do
    ri <- lookupRecordByName mctx k
    if recordCandIsReceiverDecl (Some hk) (k, ri) then Some ri else None

ctorRecordFromCompanion : ModuleCtx -> HeadKey -> String -> Option RecordInfo
ctorRecordFromCompanion mctx hk k = do
  ident <- headKeyIdent hk
  do
    cs <- omLookup k (spRows mctx.mcCells.recordPopRef.value)
    recordCandForType ident cs

pairRecordByName : ModuleCtx -> String -> Option (String, RecordInfo)
pairRecordByName mctx r = map (ri => (r, ri)) (lookupRecordByName mctx r)

-- `declared`: the record's own field names, so a genuine typo (`aeg` for
-- `age`) can be suggested (ERROR-QUALITY dim F).  When a close-enough
-- candidate exists the error gets a structured help + a machine `fix` that
-- replaces the bad field name's span with the suggestion; otherwise unchanged.
unknownFieldFresh : ModuleCtx -> String -> String -> List String -> Mono
unknownFieldFresh mctx fname rname declared =
  pushUnknownFieldMaybeSuggest mctx fname rname declared
  let v = freshVar mctx ()
  -- The field error already explained this access; poison its result
  -- var so a downstream `debug`/method use doesn't pile on a secondary
  -- `ambiguous instance` cascade (record_wrong_field).
  poisonMismatchVars mctx v v
  v

-- An assigned field of a literal or an update that the record [rname] lacks.  The
-- error stands at the whole expression, which is no place to put a name right, so a
-- near name is told and no `fix` is given.
export
pushUnknownFieldAssigned : ModuleCtx -> String -> String -> List String -> Unit
pushUnknownFieldAssigned mctx fname rname declared =
  pushTypeErrorHelp
    mctx
    TUnknownField
    (unknownFieldMsg fname rname)
    (fieldsHelp rname (suggestField fname declared) declared)

pushUnknownFieldMaybeSuggest : ModuleCtx ->
  String ->
  String ->
  List String ->
  Unit
pushUnknownFieldMaybeSuggest mctx fname rname declared =
  match suggestField fname declared
    None =>
      pushTypeErrorHelp
        mctx
        TUnknownField
        (unknownFieldMsg fname rname)
        (fieldsHelp rname None declared)
    Some sug =>
      pushTypeErrorHelpFixAt
        mctx
        TUnknownField
        mctx.mcLoc
        (unknownFieldMsg fname rname)
        (fieldsHelp rname (Some sug) declared)
        (fieldFixFrom mctx.mcLoc fname sug)

-- "did you mean" for a record field: nearest declared field name by
-- Levenshtein distance, within a fixed distance of 2.  Skip names < 3 chars
-- (too noisy at that length, same floor as resolve.mdk's `suggestName`).
-- Unlike `suggestName` — which searches EVERY in-scope name and so scales its
-- threshold down with length to avoid noise in a large candidate pool — the
-- candidate pool here is one record's OWN declared fields (typically a
-- handful), so a flat distance-2 budget is safe: it's what's needed to catch
-- a two-letter transposition (`aeg` vs `age`, distance 2) without the
-- length-scaled cap resolve.mdk uses (which would reject that exact case:
-- min(2, max(1, 3/3)) = 1).  Ties favor the lexicographically-first candidate.
-- A small local copy rather than importing resolve.mdk's `suggestName`, which
-- would cycle (nothing here imports resolve.mdk today, and this file is a
-- dependency of the pipeline stage that runs after it).
suggestField : String -> List String -> Option String
suggestField fname declared
  | stringLength fname < 3 = None
  | otherwise = map fst (bestFieldCandidate fname 2 declared None)

bestFieldCandidate : String ->
  Int ->
  List String ->
  Option (String, Int) ->
  Option (String, Int)
bestFieldCandidate fname lim xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go (c :: cs) acc
      | c == fname = go cs acc
      | otherwise = match typoWithin lim fname c
        Some d => go cs (keepBetterField c d acc)
        None => go cs acc

keepBetterField : String -> Int -> Option (String, Int) -> Option (String, Int)
keepBetterField c d None = Some (c, d)
keepBetterField c d (Some (bc, bd)) =
  if d < bd || d == bd && c < bc then Some (c, d) else Some (bc, bd)

-- push the message + return a fresh placeholder type so the continued path stays
-- in a valid state (the oracle accumulate-and-continue analog for these shapes).
export
unknownRecordFresh : ModuleCtx -> String -> Mono
unknownRecordFresh mctx name =
  pushTypeError mctx TUnknownRecord (unknownRecordMsg name)
  freshVar mctx ()

export
firstFieldName : List FieldAssign -> Option String
firstFieldName [] = None
firstFieldName ((FieldAssign fn _) :: _) = Some fn

-- Instantiate ONLY the result type, returning the shared param substitution so the
-- caller can instantiate individual fields on demand (via the field index).  The
-- fresh-var allocation is identical to `instantiateRecordOpening` (both call `freshSubst
-- paramIds`); only the per-field `substMono` trees for UNACCESSED fields are skipped,
-- and those allocate no fresh tyvars, so tyvar numbering is byte-identical.
instantiateRecordShared : ModuleCtx -> RecordInfo -> (RecordSubst, Mono)
instantiateRecordShared mctx = instantiateRecordAt mctx (sharedAuthority mctx)

-- A construction packs: an existential binder is whatever authority the fields
-- supplied for it carry, as for positional arguments.
export
instantiateRecordPacking : ModuleCtx -> RecordInfo -> (RecordSubst, Mono)
instantiateRecordPacking mctx = instantiateRecordAt mctx (id source =>
  AVar (freshInferenceAuthvar mctx id source))

instantiateRecordAt : ModuleCtx ->
  (Int -> Option (Ref Authvar) -> Authority) ->
  RecordInfo ->
  (RecordSubst, Mono)
instantiateRecordAt mctx authorityOf (RecordInfo paramIds authIds result fields _) =
  let subst = freshSubst mctx paramIds
  let esub = freshRecordRows mctx result
  let cells = recordAuthCells authIds result fields
  let asub = map (id => (id, authorityOf id (IdMap.get id cells))) authIds
  (RecordSubst subst esub asub, substMono mctx.mcGraph subst esub asub result)

-- How an update `{ v | f = e }` instantiates its record: the substitution the
-- assigned fields are read at, the type of [v], and the type of the result.
public export data RecordUpdateAt = RecordUpdateAt {
  ruFields : RecordSubst,
  ruBase : Mono,
  ruResult : Mono,
}

-- An update gives an authority binder the authority of the assigned values
-- where it replaces every field that mentions the binder: no field of the old
-- value is left to hold the result to the old one, as when the value is taken
-- apart and built again.  A parameter some kept field mentions, or that no field
-- does, keeps the index of the value.  Replacing some of the fields under an
-- existential binder would leave one binder naming two values at different
-- authorities, so that is refused; one no assigned field mentions is untouched
-- and, as at a read, recovers the top.
export
instantiateRecordUpdate : ModuleCtx ->
  String ->
  RecordInfo ->
  List String ->
  RecordUpdateAt
instantiateRecordUpdate mctx rname (RecordInfo paramIds authIds result fields _) assigned =
  let subst = freshSubst mctx paramIds
  let esub = freshRecordRows mctx result
  let cells = recordAuthCells authIds result fields
  let pairs =
    map
      (id =>
        let (old, new) =
          updateAuthority mctx rname fields assigned id (IdMap.get id cells)
        ((id, old), (id, new)))
      authIds
  let resultAt asub = substMono mctx.mcGraph subst esub asub result
  let assignedSub = map snd pairs
  RecordUpdateAt {
    ruFields = RecordSubst subst esub assignedSub,
    ruBase = resultAt (map fst pairs),
    ruResult = resultAt assignedSub,
  }

-- The authority binder [id] stands for in the value updated, and in the result.
updateAuthority : ModuleCtx ->
  String ->
  List (String, Mono) ->
  List String ->
  Int ->
  Option (Ref Authvar) ->
  (Authority, Authority)
updateAuthority mctx rname fields assigned id source =
  let mentioning =
    map
      fst
      (filterList (f => IdMap.has id (authCellsIn (snd f) Map.empty)) fields)
  let replaced = filterList (n => contains n assigned) mentioning
  let fresh _ = AVar (freshInferenceAuthvar mctx id source)
  let shared auth = (auth, auth)
  let existential = IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value
  if isEmptyL replaced then
    shared (sharedAuthority mctx id source)
  else if listLen replaced == listLen mentioning then
    (fresh (), fresh ())
  else
    if existential then
      pushTypeError
        mctx
        TAuthorityExistentialScope
        (partialExistentialUpdateMsg rname mentioning)
    shared (fresh ())

-- A universal freshens flexible, as at any use.  An existential binder is
-- opened only by a pattern; a field read or update sees the value without
-- opening it, so what it recovers is the domain's top: the value proves
-- nothing about an authority the read cannot name.
sharedAuthority : ModuleCtx -> Int -> Option (Ref Authvar) -> Authority
sharedAuthority mctx id source
  | IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value = match source
    Some cell => authTop (authvarDomain cell)
    None => authTop PUnit
  | otherwise = AVar (freshInferenceAuthvar mctx id source)

export
substRecordField : GraphCtx -> RecordSubst -> Mono -> Mono
substRecordField gctx (RecordSubst subst esub asub) fm =
  substMono gctx subst esub asub fm

export
recordFieldMap : RecordInfo -> OrdMap Mono
recordFieldMap (RecordInfo _ _ _ _ idx) = idx

export
recordFieldNames : RecordInfo -> List String
recordFieldNames (RecordInfo _ _ _ fields _) = map fst fields
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupBuiltBy" false) (mem "lookupRecordByName" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "freshSubst" false) (mem "freshRecordRows" false) (mem "freshInferenceAuthvar" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "abstractFieldMsg" false) (mem "noMethodsHelp" false) (mem "ambiguousFieldDeclsMsg" false) (mem "existentialFieldReadMsg" false) (mem "fieldFixFrom" false) (mem "fieldNotInAllCtorsMsg" false) (mem "fieldPositionDiffersMsg" false) (mem "fieldTypeDiffersMsg" false) (mem "missingFieldMsg" false) (mem "repeatedFieldMsg" false) (mem "partialExistentialUpdateMsg" false) (mem "undeclaredFieldMsg" false) (mem "fieldOfFunctionMsg" false) (mem "unknownFieldMsg" false) (mem "unknownRecordMsg" false) (mem "updateMultiCtorMsg" false) (mem "variantUpdateBaseHelp" false) (mem "variantUpdateBaseMsg" false) (mem "variantUpdateOtherCtorMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "ppTypeHere" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelp" false) (mem "pushTypeErrorHelpFixAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "CtorFieldConflict" true) (mem "RecordInfo" true) (mem "RecordSubst" true))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "producedSlotCovariants" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "authSame" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "monoSameGiven" false) (mem "recordAuthCells" false) (mem "recordOwnerModule" false) (mem "recordResultMono" false) (mem "rowSame" false) (mem "substMono" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "recordCandInfo" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false) (mem "poisonMismatchVars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authIsTop" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "authvarId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "FieldAssign" true) (mem "Ident" true) (mem "Loc" false) (mem "NameRef" true) (mem "Ns" true) (mem "TabKey" true) (mem "TyConOrigin" true) (mem "identModule" false) (mem "identityName" false) (mem "mkIdent" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "headKeyIdent" false) (mem "headKeyDecl" false) (mem "headKeyDecl" false) (mem "spCandsOf" false) (mem "spRows" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedupBy" false) (mem "typoWithin" false) (mem "fieldsHelp" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "orElseOpt" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "head" false) (mem "findMap" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "isReservedCtor" false) (mem "mangledName" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "oGetCtors" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "fieldAssignNamePair" (TyFun (TyCon "FieldAssign") (TyTuple (TyCon "String") (TyCon "Unit"))))
(DFunDef false "fieldAssignNamePair" ((PCon "FieldAssign" (PVar "fn") PWild)) (ETuple (EVar "fn") (ELit LUnit)))
(DTypeSig true "assignedFieldNames" (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "assignedFieldNames" ((PVar "fields")) (EApp (EApp (EVar "map") (ELam ((PVar "fa")) (EApp (EVar "fst") (EApp (EVar "fieldAssignNamePair") (EVar "fa"))))) (EVar "fields")))
(DTypeSig true "checkMissingFields" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Unit"))))))
(DFunDef false "checkMissingFields" ((PVar "mctx") (PVar "rname") (PVar "xs0") (PVar "supplied")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "fname") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EVar "supplied")) (EApp (EVar "go") (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TMissingField")) (EApp (EApp (EVar "missingFieldMsg") (EVar "fname")) (EVar "rname")))) (DoExpr (EApp (EVar "go") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "checkRepeatedFields" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit")))))
(DFunDef false "checkRepeatedFields" ((PVar "mctx") (PVar "rname") (PVar "fields0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "seen") (PCons (PCon "FieldAssign" (PVar "fname") (PVar "value")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EVar "seen")) (EBlock (DoLet false false (PVar "loc") (EMatch (EVar "value") (arm (PCon "ELoc" (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TRepeatedField")) (EVar "loc")) (EApp (EApp (EVar "repeatedFieldMsg") (EVar "fname")) (EVar "rname")))) (DoExpr (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "fname")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "fields0"))))
(DTypeSig true "stampedRecordHead" (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyCon "String"))))
(DFunDef false "stampedRecordHead" ((PVar "rname") (PVar "ri")) (EMatch (EApp (EVar "recordOwnerModule") (EVar "ri")) (arm (PCon "None") () (EVar "rname")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EVar "ownerQualifiedHead") (EVar "mid")) (EVar "rname")))))
(DTypeSig false "ownerQualifiedHead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ownerQualifiedHead" ((PVar "mid") (PVar "name")) (EIf (EApp (EVar "isReservedCtor") (EVar "name")) (EVar "name") (EIf (EVar "otherwise") (EApp (EApp (EVar "mangledName") (EVar "mid")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "inferFieldOfRecord" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "inferFieldOfRecord" ((PVar "dyn") (PVar "te") (PVar "rname") (PVar "ri") (PVar "fname")) (EBlock (DoLet false false (PVar "sr") (EApp (EApp (EVar "instantiateRecordShared") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "te")) (EApp (EVar "snd") (EVar "sr")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri"))) (arm (PCon "Some" (PVar "fm")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkFieldReadOpens") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rname")) (EVar "fname")) (EVar "ri")) (EVar "fm"))) (DoExpr (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EVar "fst") (EVar "sr"))) (EVar "fm"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unknownFieldFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "fname")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri"))))))))
(DTypeSig true "fieldTypeOf" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "fieldTypeOf" ((PVar "dyn") (PVar "known") (PVar "fname")) (ELet false (PVar "te") (EApp (EVar "normalize") (EVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconNameMono") (EVar "te"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EApp (EVar "lookupRecordForReceiver") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "te")) (EVar "name")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EApp (EVar "ownerDeclOfReceiver") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "te")) (EVar "fname")) (EApp (EApp (EVar "fieldOwnerNames") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "fname"))))))) (ELam ((PVar "ri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri")))) (ELam ((PVar "fm")) (ELet false (PTuple (PVar "sub") (PVar "own")) (EApp (EApp (EVar "instantiateRecordShared") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "ri")) (ELet false PWild (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "te")) (EVar "own")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "sub")) (EVar "fm")))))))))))))
(DTypeSig false "checkFieldReadOpens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "checkFieldReadOpens" ((PVar "mctx") (PVar "rname") (PVar "fname") (PCon "RecordInfo" PWild (PVar "authIds") PWild PWild PWild) (PVar "fm")) (EBlock (DoLet false false (PVar "hidden") (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")))) (EVar "authIds"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "hidden")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "onlyProduces") (EVar "mctx")) (EVar "hidden")) (EVar "fm")))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityExistentialScope")) (EApp (EApp (EVar "existentialFieldReadMsg") (EVar "rname")) (EVar "fname"))) (ELit LUnit)))))
(DTypeSig false "onlyProduces" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "onlyProduces" ((PVar "mctx") (PVar "ids") (PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "produced") (PVar "part")) (EMatch (EApp (EVar "normalize") (EVar "part")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "go") (EApp (EVar "not") (EVar "produced"))) (EVar "a")) (EBinOp "||" (EVar "produced") (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EApp (EVar "TEff") (EVar "row")))))) (EApp (EApp (EVar "go") (EVar "produced")) (EVar "b")))) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "produced")) (EVar "f")) (EMatch (EApp (EApp (EVar "producedSlotCovariants") (EVar "mctx")) (EVar "f")) (arm (PCons (PCon "True") PWild) () (EApp (EApp (EVar "go") (EVar "produced")) (EVar "x"))) (arm PWild () (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EVar "x"))))))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "produced")) (EVar "inner")) (EBinOp "||" (EVar "produced") (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EApp (EVar "TAuth") (EVar "q"))))))) (arm (PVar "other") () (EBinOp "||" (EVar "produced") (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EVar "other"))))))))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "t"))))
(DTypeSig false "mentionsAuthority" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "mentionsAuthority" ((PVar "ids") (PVar "t")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "empty"))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "cells")))) (EVar "ids")))))
(DTypeSig true "fieldSelectionWellTyped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))
(DFunDef false "fieldSelectionWellTyped" ((PVar "mctx") (PVar "te") (PVar "rname") (PVar "ri") (PVar "fname") (PVar "ft")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "ctorFieldConflictHere") (EVar "mctx")) (EVar "te")) (EVar "rname")) (EVar "ri")) (EVar "fname")) (arm (PCon "None") () (EVar "ft")) (arm (PCon "Some" (PVar "conflict")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushCtorFieldConflict") (EVar "mctx")) (EVar "fname")) (EApp (EApp (EVar "optionOr") (EVar "rname")) (EApp (EVar "headTyconNameMono") (EVar "te")))) (EVar "conflict"))) (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))))
(DTypeSig false "ctorFieldConflictHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CtorFieldConflict"))))))))
(DFunDef false "ctorFieldConflictHere" ((PVar "mctx") (PVar "te") (PVar "rname") (PVar "ri") (PVar "fname")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconMono") (EVar "te"))) (ELam ((PVar "hk")) (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "hk")) (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri")))) (EApp (EApp (EApp (EApp (EVar "ctorFieldConflict") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "rname")) (EVar "None")))))
(DTypeSig false "ctorFieldConflict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CtorFieldConflict")))))))
(DFunDef false "ctorFieldConflict" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "rname")) (EMatch (EApp (EApp (EApp (EApp (EVar "ctorSiblingWithholdingName") (EVar "mctx")) (EApp (EVar "Some") (EVar "hk"))) (EVar "fname")) (EVar "rname")) (arm (PCon "Some" (PVar "sib")) () (EApp (EVar "Some") (EApp (EVar "CtorWithholds") (EVar "sib")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk")) (arm (PCon "Some" (PAs "ctors" (PCons PWild (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "held") (EApp (EApp (EApp (EApp (EVar "ctorFieldSlots") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "orElseOpt") (EApp (EVar "firstSlotDisagreement") (EVar "held"))) (EApp (EApp (EApp (EVar "firstTypeDisagreement") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "fname")) (EVar "held")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "ctorsOfHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorsOfHead" ((PVar "mctx") (PVar "hk")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ctorOracleKeyOf") (EApp (EVar "Some") (EVar "hk")))) (ELam ((PVar "tk")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "oGetCtors") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "tk"))) (ELam ((PVar "keys")) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "identityName")) (EVar "keys"))))))))
(DData Private "CtorFieldSlot" () ((variant "CtorFieldSlot" (ConNamed (field "ctor" (TyCon "String")) (field "index" (TyCon "Int")) (field "record" (TyCon "RecordInfo"))))) ())
(DTypeSig false "ctorFieldSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CtorFieldSlot")))))))
(DFunDef false "ctorFieldSlots" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "ctors")) (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "ctorFieldSlot") (EVar "mctx")) (EVar "hk")) (EVar "fname"))) (EVar "ctors")))
(DTypeSig false "ctorFieldSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CtorFieldSlot")))))))
(DFunDef false "ctorFieldSlot" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ctorRecordOfType") (EVar "mctx")) (EVar "hk")) (EVar "k"))) (ELam ((PVar "ri")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "CtorFieldSlot") (EVar "k")) (EVar "i")) (EVar "ri")))) (EApp (EApp (EVar "elemIndex") (EVar "fname")) (EApp (EVar "recordFieldNames") (EVar "ri")))))))
(DTypeSig false "firstSlotDisagreement" (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyCon "CtorFieldConflict"))))
(DFunDef false "firstSlotDisagreement" ((PList)) (EVar "None"))
(DFunDef false "firstSlotDisagreement" ((PCons (PCon "CtorFieldSlot" (PVar "a") (PVar "i") PWild) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") (PVar "j"))) (EApp (EApp (EApp (EApp (EVar "CtorSlotsDiffer") (EVar "a")) (EVar "i")) (EVar "b")) (EVar "j")))) (EApp (EApp (EVar "slotOtherThan") (EVar "i")) (EVar "rest"))))
(DTypeSig false "slotOtherThan" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "slotOtherThan" ((PVar "i") (PVar "slots")) (EApp (EApp (EVar "findMap") (ELam ((PCon "CtorFieldSlot" (PVar "b") (PVar "j") PWild)) (EIf (EBinOp "/=" (EVar "j") (EVar "i")) (EApp (EVar "Some") (ETuple (EVar "b") (EVar "j"))) (EVar "None")))) (EVar "slots")))
(DTypeSig false "firstTypeDisagreement" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyCon "CtorFieldConflict"))))))
(DFunDef false "firstTypeDisagreement" ((PVar "_gctx") PWild (PList)) (EVar "None"))
(DFunDef false "firstTypeDisagreement" ((PVar "gctx") (PVar "fname") (PCons (PCon "CtorFieldSlot" (PVar "a") PWild (PVar "ra")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ra")))) (ELam ((PVar "ta")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeOtherThan") (EVar "gctx")) (EVar "fname")) (EVar "a")) (EVar "ra")) (EVar "ta")) (EVar "rest")))))
(DTypeSig false "typeOtherThan" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyCon "CtorFieldConflict")))))))))
(DFunDef false "typeOtherThan" ((PVar "gctx") (PVar "fname") (PVar "a") (PVar "ra") (PVar "ta") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PCon "CtorFieldSlot" (PVar "b") PWild (PVar "rb")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "rb"))) (arm (PCon "Some" (PVar "tb")) () (EBlock (DoLet false false (PCon "MethodInstantiationSubst" (PVar "tsub") (PVar "esub") (PVar "asub")) (EApp (EApp (EApp (EVar "paramRenaming") (EApp (EVar "recordResultMono") (EVar "rb"))) (EApp (EVar "recordResultMono") (EVar "ra"))) (EApp (EApp (EApp (EVar "MethodInstantiationSubst") (EListLit)) (EListLit)) (EListLit)))) (DoLet false false (PVar "tbOverA") (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "tsub")) (EVar "esub")) (EVar "asub")) (EVar "tb"))) (DoExpr (EIf (EApp (EApp (EVar "fieldTypeSame") (EVar "ta")) (EVar "tbOverA")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CtorTypesDiffer") (EVar "a")) (EVar "ta")) (EVar "b")) (EVar "tbOverA"))))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "paramRenaming" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "MethodInstantiationSubst") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "paramRenaming" ((PVar "from") (PVar "to") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "from")) (arm (PCon "TApp" (PVar "f1") (PVar "a1")) () (EMatch (EApp (EVar "normalize") (EVar "to")) (arm (PCon "TApp" (PVar "f2") (PVar "a2")) () (EApp (EApp (EApp (EVar "paramRenaming") (EVar "f1")) (EVar "f2")) (EApp (EApp (EApp (EVar "renameParam") (EApp (EVar "normalize") (EVar "a1"))) (EVar "a2")) (EVar "acc")))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc"))))
(DTypeSig false "renameParam" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "MethodInstantiationSubst") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "renameParam" ((PCon "TVar" (PVar "c")) (PVar "to") (PVar "acc")) (ERecordUpdate (EVar "acc") ((fa "misTypeSubst" (EBinOp "::" (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EVar "to")) (EFieldAccess (EVar "acc") "misTypeSubst"))))))
(DFunDef false "renameParam" ((PCon "TEff" (PCon "EffRow" (PList) (PCon "Some" (PVar "e1")))) (PCon "TEff" (PCon "EffRow" (PList) (PCon "Some" (PVar "e2")))) (PVar "acc")) (ERecordUpdate (EVar "acc") ((fa "misEffectSubst" (EBinOp "::" (ETuple (EApp (EVar "effvarId") (EVar "e1")) (EVar "e2")) (EFieldAccess (EVar "acc") "misEffectSubst"))))))
(DFunDef false "renameParam" ((PCon "TAuth" (PCon "AVar" (PVar "q1"))) (PCon "TAuth" (PVar "q2")) (PVar "acc")) (ERecordUpdate (EVar "acc") ((fa "misAuthSubst" (EBinOp "::" (ETuple (EApp (EVar "authvarId") (EVar "q1")) (EVar "q2")) (EFieldAccess (EVar "acc") "misAuthSubst"))))))
(DFunDef false "renameParam" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "fieldTypeSame" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "fieldTypeSame" ((PVar "x") (PVar "y")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "x")) (EApp (EVar "normalize") (EVar "y"))) (arm (PTuple (PCon "TFun" (PVar "a1") (PVar "r1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "r2") (PVar "b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "fieldTypeSame") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "rowSame") (EVar "r1")) (EVar "r2"))) (EApp (EApp (EVar "fieldTypeSame") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) () (EBinOp "&&" (EApp (EApp (EVar "fieldTypeSame") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "fieldTypeSame") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TEff" (PVar "r1")) (PCon "TEff" (PVar "r2"))) () (EApp (EApp (EVar "rowSame") (EVar "r1")) (EVar "r2"))) (arm (PTuple (PCon "TQual" (PVar "t1") (PVar "q1")) (PCon "TQual" (PVar "t2") (PVar "q2"))) () (EBinOp "&&" (EApp (EApp (EVar "fieldTypeSame") (EVar "t1")) (EVar "t2")) (EApp (EApp (EVar "authSame") (EVar "q1")) (EVar "q2")))) (arm (PTuple (PCon "TAuth" (PVar "q1")) (PCon "TAuth" (PVar "q2"))) () (EApp (EApp (EVar "authSame") (EVar "q1")) (EVar "q2"))) (arm (PTuple (PCon "TFun" PWild PWild PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TApp" PWild PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TEff" PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TAuth" PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TQual" (PVar "t1") (PVar "q1")) (PVar "b")) () (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "q1")) (EApp (EApp (EVar "fieldTypeSame") (EVar "t1")) (EVar "b")))) (arm (PTuple (PVar "a") (PCon "TQual" (PVar "t2") (PVar "q2"))) () (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "q2")) (EApp (EApp (EVar "fieldTypeSame") (EVar "a")) (EVar "t2")))) (arm (PTuple (PVar "a") (PVar "b")) () (EApp (EApp (EVar "monoSameGiven") (EVar "a")) (EVar "b")))))
(DTypeSig false "pushCtorFieldConflict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CtorFieldConflict") (TyCon "Unit"))))))
(DFunDef false "pushCtorFieldConflict" ((PVar "mctx") (PVar "fname") (PVar "tname") (PCon "CtorWithholds" (PVar "sib"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TFieldNotInAllCtors")) (EApp (EApp (EApp (EVar "fieldNotInAllCtorsMsg") (EVar "fname")) (EVar "tname")) (EVar "sib"))))
(DFunDef false "pushCtorFieldConflict" ((PVar "mctx") (PVar "fname") (PVar "tname") (PCon "CtorSlotsDiffer" (PVar "a") (PVar "i") (PVar "b") (PVar "j"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TFieldPositionDiffers")) (EApp (EApp (EApp (EApp (EVar "fieldPositionDiffersMsg") (EVar "fname")) (EVar "tname")) (ETuple (EVar "a") (EVar "i"))) (ETuple (EVar "b") (EVar "j")))))
(DFunDef false "pushCtorFieldConflict" ((PVar "mctx") (PVar "fname") (PVar "tname") (PCon "CtorTypesDiffer" (PVar "a") (PVar "ta") (PVar "b") (PVar "tb"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TFieldTypeDiffers")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fieldTypeDiffersMsg") (EVar "fname")) (EVar "tname")) (EVar "a")) (EVar "ta")) (EVar "b")) (EVar "tb"))))
(DTypeSig true "recordUpdateWellTyped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "recordUpdateWellTyped" ((PVar "mctx") (PVar "bt") (PVar "rname") (PVar "ri") (PVar "fn")) (EMatch (EApp (EVar "headTyconMono") (EVar "bt")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "hk")) () (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "hk")) (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri")))) (EMatch (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk")) (arm (PCon "Some" (PAs "ctors" (PCons PWild (PCons PWild PWild)))) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUpdateMultiCtor")) (EApp (EApp (EApp (EApp (EApp (EVar "updateMultiCtorMsg") (EVar "fn")) (EApp (EApp (EVar "optionOr") (EVar "rname")) (EApp (EVar "headTyconNameMono") (EVar "bt")))) (EVar "rname")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "fn")))) (EApp (EVar "recordFieldNames") (EVar "ri")))) (EVar "ctors")))) (arm PWild () (ELit LUnit))) (ELit LUnit)))))
(DTypeSig true "variantUpdateBase" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit"))))))))))
(DFunDef false "variantUpdateBase" ((PVar "env") (PVar "loc") (PVar "name") (PVar "cname") (PVar "origin") (PVar "ri") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "result") (EApp (EVar "recordResultMono") (EVar "ri"))) (DoExpr (EMatch (EApp (EVar "headTyconMono") (EVar "result")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "hk")) () (EMatch (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk")) (arm (PCon "Some" (PAs "ctors" (PCons PWild (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "built") (EApp (EApp (EVar "builtCtor") (EVar "env")) (EApp (EVar "stripLocE") (EVar "base")))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "cname"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "wanted")) (EBinOp "==" (EVar "built") (EVar "wanted"))) (ELit LUnit) (EMatch (ETuple (EVar "name") (EVar "built")) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PAs "ctor" (PCon "Ident" PWild PWild (PVar "other"))))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TVariantUpdateBase")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "variantUpdateOtherCtorMsg") (EVar "x")) (EVar "cname")) (EVar "other")) (EApp (EVar "identModule") (EVar "ctor"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TVariantUpdateBase")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "variantUpdateBaseMsg") (EVar "name")) (EVar "cname")) (EApp (EApp (EVar "optionOr") (EVar "cname")) (EApp (EVar "headTyconNameMono") (EVar "result")))) (EVar "ctors"))) (EApp (EApp (EApp (EVar "variantUpdateBaseHelp") (EVar "name")) (EVar "cname")) (EApp (EVar "firstFieldName") (EVar "fields")))) (EVar "None")))))))) (arm PWild () (ELit LUnit))))))))
(DTypeSig false "builtCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Ident")))))
(DFunDef false "builtCtor" ((PVar "env") (PCon "ERef" (PVar "x") (PCon "Local" (PVar "binder")))) (EMatch (EApp (EApp (EVar "lookupBuiltBy") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PTuple (PVar "bound") (PVar "ctor"))) ((GBool (EBinOp "==" (EVar "bound") (EVar "binder")))) (EApp (EVar "Some") (EVar "ctor"))) (arm PWild () (EVar "None"))))
(DFunDef false "builtCtor" ((PVar "env") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "lookupBuiltBy") (EVar "env")) (EVar "x"))))
(DFunDef false "builtCtor" (PWild PWild) (EVar "None"))
(DTypeSig false "fieldOwnerNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldOwnerNames" ((PVar "mctx") (PVar "fname")) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "fieldOwnerDeclares") (EVar "mctx")) (EVar "fname"))) (EApp (EApp (EVar "fieldOwnerReachFilter") (EVar "mctx")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fname")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value")))))))
(DTypeSig false "fieldOwnerDeclares" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fieldOwnerDeclares" ((PVar "mctx") (PVar "fname") (PVar "k")) (EApp (EApp (EVar "any") (EApp (EVar "fieldDeclReachable") (EVar "mctx"))) (EApp (EApp (EApp (EVar "keyFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "k"))))
(DTypeSig false "fieldOwnerReachFilter" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldOwnerReachFilter" ((PVar "mctx") (PVar "owners")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef") "value")) (ELit (LInt 0))) (EVar "owners") (EApp (EApp (EVar "filterList") (EApp (EVar "fieldOwnerReachable") (EVar "mctx"))) (EVar "owners"))))
(DTypeSig false "fieldOwnerReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "fieldOwnerReachable" ((PVar "mctx") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerModulesRef") "value")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "mids")) () (EApp (EApp (EVar "fieldOwnerAnyReachable") (EVar "mctx")) (EVar "mids")))))
(DTypeSig false "fieldOwnerAnyReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "fieldOwnerAnyReachable" ((PVar "mctx") (PVar "owners")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef") "value")))) (EVar "owners")))
(DTypeSig true "resolveFieldRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "resolveFieldRecord" ((PVar "mctx") (PVar "te") (PVar "fname")) (EMatch (EApp (EVar "headTyconNameMono") (EVar "te")) (arm (PCon "Some" (PVar "r")) () (EMatch (EApp (EApp (EApp (EVar "lookupRecordForReceiver") (EVar "mctx")) (EVar "te")) (EVar "r")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (ETuple (EVar "r") (EVar "ri")))) (arm (PCon "None") () (EIf (EApp (EApp (EApp (EVar "fieldsHiddenHere") (EVar "mctx")) (EApp (EApp (EVar "receiverTypeWord") (EVar "te")) (EVar "r"))) (EVar "r")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAbstractField")) (EApp (EApp (EVar "abstractFieldMsg") (EVar "r")) (EVar "fname")))) (DoExpr (EVar "None"))) (EApp (EApp (EApp (EVar "resolveFieldByOwners") (EVar "mctx")) (EVar "te")) (EVar "fname")))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "resolveFieldByOwners") (EVar "mctx")) (EVar "te")) (EVar "fname")))))
(DTypeSig false "fieldsHiddenHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fieldsHiddenHere" ((PVar "mctx") (PVar "word") (PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "word")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "abstractRecordTypesRef") "value")) (EBinOp "/=" (EVar "word") (EApp (EApp (EVar "typeTagOf") (EApp (EVar "OriginModule") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value"))) (EVar "r")))))
(DTypeSig false "lookupRecordForReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "lookupRecordForReceiver" ((PVar "mctx") (PVar "te") (PVar "r")) (EMatch (EApp (EApp (EApp (EVar "recordForReceiverIdent") (EVar "mctx")) (EVar "te")) (EVar "r")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "r"))) (ELam ((PVar "ri")) (EIf (EApp (EApp (EVar "recordOfOtherType") (EVar "te")) (EVar "ri")) (EVar "None") (EApp (EVar "Some") (EVar "ri"))))))))
(DTypeSig false "recordOfOtherType" (TyFun (TyCon "Mono") (TyFun (TyCon "RecordInfo") (TyCon "Bool"))))
(DFunDef false "recordOfOtherType" ((PVar "te") (PCon "RecordInfo" PWild PWild (PVar "res") PWild PWild)) (EMatch (ETuple (EApp (EVar "receiverTypeIdent") (EVar "te")) (EApp (EVar "receiverTypeIdent") (EVar "res"))) (arm (PTuple (PCon "Some" (PCon "Ident" PWild (PVar "wo") (PVar "wn"))) (PCon "Some" (PCon "Ident" PWild (PVar "ro") (PVar "rn")))) () (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "wn") (EVar "rn")) (EBinOp "==" (EVar "wo") (EVar "ro"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "recordForReceiverIdent" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "recordForReceiverIdent" ((PVar "mctx") (PVar "te") (PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "r")) (EApp (EVar "spRows") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (ELam ((PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "receiverTypeIdent") (EVar "te"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "recordCandForType") (EVar "ident")) (EVar "cs")))))))
(DTypeSig false "receiverTypeWord" (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "receiverTypeWord" ((PVar "te") (PVar "r")) (EMatch (EApp (EVar "headTyconMono") (EVar "te")) (arm (PCon "Some" (PVar "hk")) () (EApp (EVar "headKeyTag") (EVar "hk"))) (arm (PCon "None") () (EVar "r"))))
(DTypeSig false "receiverTypeIdent" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "receiverTypeIdent" ((PVar "te")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconMono") (EVar "te"))) (ELam ((PVar "hk")) (EApp (EVar "headKeyIdent") (EVar "hk")))))
(DTypeSig false "recordCandForType" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "Option") (TyCon "RecordInfo")))))
(DFunDef false "recordCandForType" ((PVar "want") (PVar "cands")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "ci") (PVar "tyName") (PVar "ri"))) (EIf (EApp (EApp (EApp (EVar "recordCandIsType") (EVar "want")) (EVar "ci")) (EVar "tyName")) (EApp (EVar "Some") (EVar "ri")) (EVar "None")))) (EVar "cands")))
(DTypeSig false "recordCandIsType" (TyFun (TyCon "Ident") (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "recordCandIsType" ((PCon "Ident" PWild (PVar "wio") (PVar "wname")) (PCon "Ident" PWild (PVar "cio") PWild) (PVar "tyName")) (EBinOp "&&" (EBinOp "==" (EVar "tyName") (EVar "wname")) (EBinOp "==" (EVar "cio") (EVar "wio"))))
(DTypeSig false "recordCandIsReceiverDecl" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "recordCandIsReceiverDecl" ((PVar "rk") (PTuple PWild (PVar "ri"))) (EBinOp "==" (EVar "rk") (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri")))))
(DTypeSig false "resolveFieldByOwners" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "resolveFieldByOwners" ((PVar "mctx") (PVar "te") (PVar "fname")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "fname"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ownerDeclOfReceiver") (EVar "mctx")) (EVar "te")) (EVar "fname")) (EVar "owners")) (arm (PCon "Some" (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm (PCon "None") () (EMatch (EVar "owners") (arm (PList) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushUndeclaredField") (EVar "mctx")) (EVar "fname")) (EApp (EVar "normalize") (EVar "te")))) (DoExpr (EVar "None")))) (arm PWild () (EMatch (EApp (EVar "normalize") (EVar "te")) (arm (PCon "TVar" PWild) () (EApp (EApp (EApp (EVar "resolveFieldUnknownReceiver") (EVar "mctx")) (EVar "fname")) (EVar "owners"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "resolveFieldOwnersNarrowed") (EVar "mctx")) (EVar "te")) (EVar "fname")) (EVar "owners")))))))))))
(DTypeSig false "pushUndeclaredField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "pushUndeclaredField" ((PVar "mctx") (PVar "fname") (PVar "te")) (EBlock (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "noOwnerFieldMsg") (EVar "mctx")) (EVar "fname")) (EVar "te"))) (DoExpr (EMatch (EVar "te") (arm (PCon "TFun" PWild PWild PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg"))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "te")) (EVar "te"))))) (arm (PCon "TVar" PWild) () (EMatch (EApp (EApp (EVar "suggestFieldInReach") (EVar "mctx")) (EVar "fname")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg")) (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "`?"))))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg")) (EApp (EVar "noMethodsHelp") (EVar "fname"))))))))
(DTypeSig false "suggestFieldInReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestFieldInReach" ((PVar "mctx") (PVar "fname")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "fname")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EVar "min") (ELit (LInt 2))) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "fname")) (ELit (LInt 3)))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "omKeys") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value")) (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "typoWithin") (EVar "limit")) (EVar "fname")) (EVar "f")))))) (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "f"))))))) (ELam ((PVar "near")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "bestFieldCandidate") (EVar "fname")) (EVar "limit")) (EVar "near")) (EVar "None"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noOwnerFieldMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "noOwnerFieldMsg" ((PVar "mctx") (PVar "fname") (PAs "te" (PCon "TFun" PWild PWild PWild))) (EApp (EApp (EVar "fieldOfFunctionMsg") (EVar "fname")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))
(DFunDef false "noOwnerFieldMsg" ((PVar "mctx") (PVar "fname") (PVar "te")) (EApp (EApp (EVar "undeclaredFieldMsg") (EVar "fname")) (EApp (EApp (EVar "knownReceiver") (EVar "mctx")) (EVar "te"))))
(DTypeSig false "knownReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "knownReceiver" (PWild (PCon "TVar" PWild)) (EVar "None"))
(DFunDef false "knownReceiver" ((PVar "mctx") (PVar "te")) (EApp (EVar "Some") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))
(DTypeSig true "fieldReadWaits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fieldReadWaits" ((PVar "mctx") (PCon "TVar" PWild) (PVar "fname")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "fname"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "visibleFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "owners")) (arm (PList PWild) () (EVar "False")) (arm (PList) () (EBinOp ">" (EApp (EVar "listLen") (EVar "owners")) (ELit (LInt 1)))) (arm PWild () (EVar "True"))))))
(DFunDef false "fieldReadWaits" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "valueReadWaits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "valueReadWaits" ((PVar "mctx") (PCon "TVar" PWild)) (EMatch (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (ELit (LString "value"))) (arm (PList) () (EVar "False")) (arm PWild () (EVar "True"))))
(DFunDef false "valueReadWaits" (PWild PWild) (EVar "False"))
(DTypeSig true "receiverDeclaresField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "receiverDeclaresField" ((PVar "mctx") (PVar "te") (PVar "fname")) (EMatch (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "fname")) (arm (PList) () (EVar "False")) (arm (PVar "owners") () (EMatch (EApp (EVar "headTyconMono") (EVar "te")) (arm (PCon "None") () (EVar "False")) (arm (PVar "rk") () (EApp (EApp (EVar "any") (EApp (EVar "recordCandIsReceiverDecl") (EVar "rk"))) (EApp (EApp (EApp (EVar "visibleFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "owners"))))))))
(DTypeSig false "resolveFieldUnknownReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "resolveFieldUnknownReceiver" ((PVar "mctx") (PVar "fname") (PVar "owners")) (EMatch (EApp (EApp (EApp (EVar "visibleFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "owners")) (arm (PList (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm (PList) () (EApp (EApp (EVar "refuseUnknownField") (EVar "mctx")) (EApp (EApp (EVar "undeclaredFieldMsg") (EVar "fname")) (EVar "None")))) (arm (PVar "cands") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAmbiguousField")) (EApp (EApp (EApp (EApp (EVar "ambiguousFieldDeclsMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "fname")) (EVar "owners")) (EVar "cands")))) (DoExpr (EVar "None"))))))
(DTypeSig false "visibleFieldDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "visibleFieldDecls" ((PVar "mctx") (PVar "fname") (PVar "owners")) (EApp (EApp (EVar "dedupBy") (EVar "fieldDeclTypeKey")) (EApp (EApp (EVar "fieldDeclReachFilter") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "keyFieldDecls") (EVar "mctx")) (EVar "fname"))) (EVar "owners")))))
(DTypeSig false "keyFieldDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "keyFieldDecls" ((PVar "mctx") (PVar "fname") (PVar "k")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EApp (EVar "recordFieldMap") (EApp (EVar "snd") (EVar "c")))))) (EApp (EApp (EVar "declsKeyed") (EVar "mctx")) (EVar "k"))))
(DTypeSig false "declsKeyed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "declsKeyed" ((PVar "mctx") (PVar "k")) (EMatch (EApp (EApp (EVar "spCandsOf") (EVar "k")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")) (arm (PList) () (EApp (EVar "toList") (EApp (EApp (EVar "pairRecordByName") (EVar "mctx")) (EVar "k")))) (arm (PVar "cands") () (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "k") (EApp (EVar "recordCandInfo") (EVar "c"))))) (EVar "cands")))))
(DTypeSig false "fieldDeclReachFilter" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "fieldDeclReachFilter" ((PVar "mctx") (PVar "cands")) (EApp (EApp (EVar "filterList") (EApp (EVar "fieldDeclReachable") (EVar "mctx"))) (EVar "cands")))
(DTypeSig false "fieldDeclReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "fieldDeclReachable" ((PVar "mctx") (PTuple PWild (PVar "ri"))) (EMatch (EApp (EVar "recordOwnerModule") (EVar "ri")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "mid")) () (EBlock (DoLet false false (PVar "reach") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef") "value")) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "omSize") (EVar "reach")) (ELit (LInt 0))) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "reach"))))))))
(DTypeSig false "fieldDeclTypeKey" (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "String")))
(DFunDef false "fieldDeclTypeKey" ((PTuple (PVar "k") (PVar "ri"))) (EMatch (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri"))) (arm (PCon "Some" (PVar "hk")) () (EApp (EVar "headKeyTag") (EVar "hk"))) (arm (PCon "None") () (EVar "k"))))
(DTypeSig false "ownerDeclOfReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))))
(DFunDef false "ownerDeclOfReceiver" ((PVar "_mctx") PWild PWild (PList)) (EVar "None"))
(DFunDef false "ownerDeclOfReceiver" ((PVar "mctx") (PVar "te") (PVar "fname") (PVar "owners")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "receiverTypeIdent") (EVar "te"))) (ELam ((PVar "ident")) (ELet false (PVar "declaring") (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "ri"))) (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri"))))) (EApp (EApp (EApp (EVar "ownerDeclMatches") (EVar "mctx")) (EVar "ident")) (EVar "owners"))) (EMatch (EApp (EApp (EVar "dedupBy") (EVar "fieldDeclTypeKey")) (EVar "declaring")) (arm (PList (PTuple (PVar "k") (PVar "ri"))) () (EIf (EApp (EApp (EApp (EApp (EVar "narrowingBlockedByCtorSibling") (EVar "mctx")) (EApp (EVar "headTyconMono") (EVar "te"))) (EVar "fname")) (EVar "k")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "k") (EVar "ri"))))) (arm PWild () (EVar "None")))))))
(DTypeSig false "ownerDeclMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "ownerDeclMatches" ((PVar "mctx") (PVar "ident") (PVar "owners")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "k") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EApp (EVar "spRows") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EApp (EVar "recordCandForType") (EVar "ident")) (EVar "cs")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "ri")) () (EBinOp "::" (ETuple (EVar "k") (EVar "ri")) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "owners"))))
(DTypeSig false "resolveFieldOwnersNarrowed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))))
(DFunDef false "resolveFieldOwnersNarrowed" ((PVar "mctx") (PVar "te") (PVar "fname") (PVar "owners")) (EBlock (DoLet false false (PVar "rk") (EApp (EVar "headTyconMono") (EVar "te"))) (DoLet false false (PVar "declaring") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "keyFieldDecls") (EVar "mctx")) (EVar "fname"))) (EVar "owners"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "dedupBy") (EVar "fieldDeclTypeKey")) (EApp (EApp (EVar "filterList") (EApp (EVar "recordCandIsReceiverDecl") (EVar "rk"))) (EVar "declaring")))) (DoExpr (EMatch (EVar "own") (arm (PList (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm PWild () (EMatch (EVar "te") (arm (PCon "TFun" PWild PWild PWild) () (EBlock (DoLet false false (PVar "refused") (EApp (EApp (EVar "refuseUnknownField") (EVar "mctx")) (EApp (EApp (EVar "fieldOfFunctionMsg") (EVar "fname")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "te")) (EVar "te"))) (DoExpr (EVar "refused")))) (arm PWild ((GBool (EApp (EVar "isSome") (EVar "rk")))) (EMatch (EApp (EApp (EVar "find") (EApp (EVar "sameSpelledRecord") (EVar "te"))) (EVar "declaring")) (arm (PCon "Some" (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm (PCon "None") () (EApp (EApp (EVar "refuseUnknownField") (EVar "mctx")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))))) (arm PWild () (EApp (EVar "head") (EApp (EApp (EVar "fieldDeclReachFilter") (EVar "mctx")) (EVar "declaring"))))))))))
(DTypeSig false "sameSpelledRecord" (TyFun (TyCon "Mono") (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "sameSpelledRecord" ((PVar "te") (PTuple PWild (PVar "ri"))) (EBinOp "==" (EApp (EVar "headTyconNameMono") (EVar "te")) (EApp (EVar "headTyconNameMono") (EApp (EVar "recordResultMono") (EVar "ri")))))
(DTypeSig false "refuseUnknownField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "refuseUnknownField" ((PVar "mctx") (PVar "msg")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg"))) (DoExpr (EVar "None"))))
(DTypeSig false "narrowingBlockedByCtorSibling" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "narrowingBlockedByCtorSibling" ((PVar "mctx") (PVar "rk") (PVar "fname") (PVar "survivorKey")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "ctorSiblingWithholdingName") (EVar "mctx")) (EVar "rk")) (EVar "fname")) (EVar "survivorKey"))))
(DTypeSig false "ctorSiblingWithholdingName" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "ctorSiblingWithholdingName" ((PVar "_mctx") (PCon "None") PWild PWild) (EVar "None"))
(DFunDef false "ctorSiblingWithholdingName" ((PVar "mctx") (PCon "Some" (PVar "hk")) (PVar "fname") (PVar "survivorKey")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk"))) (ELam ((PVar "ctors")) (EApp (EApp (EApp (EApp (EApp (EVar "firstCtorSiblingWithholding") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "survivorKey")) (EVar "ctors")))))
(DTypeSig false "ctorOracleKeyOf" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "ctorOracleKeyOf" ((PCon "None")) (EVar "None"))
(DFunDef false "ctorOracleKeyOf" ((PCon "Some" (PVar "hk"))) (EApp (EVar "headKeyDecl") (EVar "hk")))
(DTypeSig false "firstCtorSiblingWithholding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "firstCtorSiblingWithholding" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "skey") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "k") (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "skey")) (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EApp (EApp (EApp (EVar "ctorSiblingWithholds") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "k")) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ctorSiblingWithholds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "ctorSiblingWithholds" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "k")) (EMatch (EApp (EApp (EApp (EVar "ctorRecordOfType") (EVar "mctx")) (EVar "hk")) (EVar "k")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "isNone") (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri"))))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "ctorRecordOfType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "ctorRecordOfType" ((PVar "mctx") (PVar "hk") (PVar "k")) (EMatch (EApp (EApp (EApp (EVar "ctorRecordFromCompanion") (EVar "mctx")) (EVar "hk")) (EVar "k")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "k"))) (ELam ((PVar "ri")) (EIf (EApp (EApp (EVar "recordCandIsReceiverDecl") (EApp (EVar "Some") (EVar "hk"))) (ETuple (EVar "k") (EVar "ri"))) (EApp (EVar "Some") (EVar "ri")) (EVar "None")))))))
(DTypeSig false "ctorRecordFromCompanion" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "ctorRecordFromCompanion" ((PVar "mctx") (PVar "hk") (PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headKeyIdent") (EVar "hk"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "k")) (EApp (EVar "spRows") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (ELam ((PVar "cs")) (EApp (EApp (EVar "recordCandForType") (EVar "ident")) (EVar "cs")))))))
(DTypeSig false "pairRecordByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "pairRecordByName" ((PVar "mctx") (PVar "r")) (EApp (EApp (EVar "map") (ELam ((PVar "ri")) (ETuple (EVar "r") (EVar "ri")))) (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "r"))))
(DTypeSig false "unknownFieldFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Mono"))))))
(DFunDef false "unknownFieldFresh" ((PVar "mctx") (PVar "fname") (PVar "rname") (PVar "declared")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushUnknownFieldMaybeSuggest") (EVar "mctx")) (EVar "fname")) (EVar "rname")) (EVar "declared"))) (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig true "pushUnknownFieldAssigned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "pushUnknownFieldAssigned" ((PVar "mctx") (PVar "fname") (PVar "rname") (PVar "declared")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname"))) (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "rname")) (EApp (EApp (EVar "suggestField") (EVar "fname")) (EVar "declared"))) (EVar "declared"))))
(DTypeSig false "pushUnknownFieldMaybeSuggest" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "pushUnknownFieldMaybeSuggest" ((PVar "mctx") (PVar "fname") (PVar "rname") (PVar "declared")) (EMatch (EApp (EApp (EVar "suggestField") (EVar "fname")) (EVar "declared")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname"))) (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "rname")) (EVar "None")) (EVar "declared")))) (arm (PCon "Some" (PVar "sug")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TUnknownField")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname"))) (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "rname")) (EApp (EVar "Some") (EVar "sug"))) (EVar "declared"))) (EApp (EApp (EApp (EVar "fieldFixFrom") (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "fname")) (EVar "sug"))))))
(DTypeSig false "suggestField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestField" ((PVar "fname") (PVar "declared")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "fname")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "bestFieldCandidate") (EVar "fname")) (ELit (LInt 2))) (EVar "declared")) (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bestFieldCandidate" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "bestFieldCandidate" ((PVar "fname") (PVar "lim") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EIf (EBinOp "==" (EVar "c") (EVar "fname")) (EApp (EApp (EVar "go") (EVar "cs")) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "typoWithin") (EVar "lim")) (EVar "fname")) (EVar "c")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EVar "go") (EVar "cs")) (EApp (EApp (EApp (EVar "keepBetterField") (EVar "c")) (EVar "d")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "cs")) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "keepBetterField" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "keepBetterField" ((PVar "c") (PVar "d") (PCon "None")) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))))
(DFunDef false "keepBetterField" ((PVar "c") (PVar "d") (PCon "Some" (PTuple (PVar "bc") (PVar "bd")))) (EIf (EBinOp "||" (EBinOp "<" (EVar "d") (EVar "bd")) (EBinOp "&&" (EBinOp "==" (EVar "d") (EVar "bd")) (EBinOp "<" (EVar "c") (EVar "bc")))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))) (EApp (EVar "Some") (ETuple (EVar "bc") (EVar "bd")))))
(DTypeSig true "unknownRecordFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "unknownRecordFresh" ((PVar "mctx") (PVar "name")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownRecord")) (EApp (EVar "unknownRecordMsg") (EVar "name")))) (DoExpr (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig true "firstFieldName" (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "firstFieldName" ((PList)) (EVar "None"))
(DFunDef false "firstFieldName" ((PCons (PCon "FieldAssign" (PVar "fn") PWild) PWild)) (EApp (EVar "Some") (EVar "fn")))
(DTypeSig false "instantiateRecordShared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RecordInfo") (TyTuple (TyCon "RecordSubst") (TyCon "Mono")))))
(DFunDef false "instantiateRecordShared" ((PVar "mctx")) (EApp (EApp (EVar "instantiateRecordAt") (EVar "mctx")) (EApp (EVar "sharedAuthority") (EVar "mctx"))))
(DTypeSig true "instantiateRecordPacking" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RecordInfo") (TyTuple (TyCon "RecordSubst") (TyCon "Mono")))))
(DFunDef false "instantiateRecordPacking" ((PVar "mctx")) (EApp (EApp (EVar "instantiateRecordAt") (EVar "mctx")) (ELam ((PVar "id") (PVar "source")) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EVar "source"))))))
(DTypeSig false "instantiateRecordAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority"))) (TyFun (TyCon "RecordInfo") (TyTuple (TyCon "RecordSubst") (TyCon "Mono"))))))
(DFunDef false "instantiateRecordAt" ((PVar "mctx") (PVar "authorityOf") (PCon "RecordInfo" (PVar "paramIds") (PVar "authIds") (PVar "result") (PVar "fields") PWild)) (EBlock (DoLet false false (PVar "subst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "paramIds"))) (DoLet false false (PVar "esub") (EApp (EApp (EVar "freshRecordRows") (EVar "mctx")) (EVar "result"))) (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "recordAuthCells") (EVar "authIds")) (EVar "result")) (EVar "fields"))) (DoLet false false (PVar "asub") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EApp (EApp (EVar "authorityOf") (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))))) (EVar "authIds"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "RecordSubst") (EVar "subst")) (EVar "esub")) (EVar "asub")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "result"))))))
(DData Public "RecordUpdateAt" () ((variant "RecordUpdateAt" (ConNamed (field "ruFields" (TyCon "RecordSubst")) (field "ruBase" (TyCon "Mono")) (field "ruResult" (TyCon "Mono"))))) ())
(DTypeSig true "instantiateRecordUpdate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "RecordUpdateAt"))))))
(DFunDef false "instantiateRecordUpdate" ((PVar "mctx") (PVar "rname") (PCon "RecordInfo" (PVar "paramIds") (PVar "authIds") (PVar "result") (PVar "fields") PWild) (PVar "assigned")) (EBlock (DoLet false false (PVar "subst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "paramIds"))) (DoLet false false (PVar "esub") (EApp (EApp (EVar "freshRecordRows") (EVar "mctx")) (EVar "result"))) (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "recordAuthCells") (EVar "authIds")) (EVar "result")) (EVar "fields"))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EBlock (DoLet false false (PTuple (PVar "old") (PVar "new")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "updateAuthority") (EVar "mctx")) (EVar "rname")) (EVar "fields")) (EVar "assigned")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))) (DoExpr (ETuple (ETuple (EVar "id") (EVar "old")) (ETuple (EVar "id") (EVar "new"))))))) (EVar "authIds"))) (DoLet false true (PVar "resultAt") (ELam ((PVar "asub")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "result")))) (DoLet false false (PVar "assignedSub") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "pairs"))) (DoExpr (ERecordCreate "RecordUpdateAt" ((fa "ruFields" (EApp (EApp (EApp (EVar "RecordSubst") (EVar "subst")) (EVar "esub")) (EVar "assignedSub"))) (fa "ruBase" (EApp (EVar "resultAt") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "pairs")))) (fa "ruResult" (EApp (EVar "resultAt") (EVar "assignedSub"))))))))
(DTypeSig false "updateAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "Authority") (TyCon "Authority")))))))))
(DFunDef false "updateAuthority" ((PVar "mctx") (PVar "rname") (PVar "fields") (PVar "assigned") (PVar "id") (PVar "source")) (EBlock (DoLet false false (PVar "mentioning") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EApp (EApp (EVar "authCellsIn") (EApp (EVar "snd") (EVar "f"))) (EVar "Map.empty"))))) (EVar "fields")))) (DoLet false false (PVar "replaced") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "assigned")))) (EVar "mentioning"))) (DoLet false true (PVar "fresh") (ELam (PWild) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EVar "source"))))) (DoLet false true (PVar "shared") (ELam ((PVar "auth")) (ETuple (EVar "auth") (EVar "auth")))) (DoLet false false (PVar "existential") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "replaced")) (EApp (EVar "shared") (EApp (EApp (EApp (EVar "sharedAuthority") (EVar "mctx")) (EVar "id")) (EVar "source"))) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "replaced")) (EApp (EVar "listLen") (EVar "mentioning"))) (ETuple (EApp (EVar "fresh") (ELit LUnit)) (EApp (EVar "fresh") (ELit LUnit))) (EBlock (DoExpr (EIf (EVar "existential") (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityExistentialScope")) (EApp (EApp (EVar "partialExistentialUpdateMsg") (EVar "rname")) (EVar "mentioning"))) (ELit LUnit))) (DoExpr (EApp (EVar "shared") (EApp (EVar "fresh") (ELit LUnit))))))))))
(DTypeSig false "sharedAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority")))))
(DFunDef false "sharedAuthority" ((PVar "mctx") (PVar "id") (PVar "source")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")) (EMatch (EVar "source") (arm (PCon "Some" (PVar "cell")) () (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))) (arm (PCon "None") () (EApp (EVar "authTop") (EVar "PUnit")))) (EIf (EVar "otherwise") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EVar "source"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "substRecordField" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "substRecordField" ((PVar "gctx") (PCon "RecordSubst" (PVar "subst") (PVar "esub") (PVar "asub")) (PVar "fm")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "fm")))
(DTypeSig true "recordFieldMap" (TyFun (TyCon "RecordInfo") (TyApp (TyCon "OrdMap") (TyCon "Mono"))))
(DFunDef false "recordFieldMap" ((PCon "RecordInfo" PWild PWild PWild PWild (PVar "idx"))) (EVar "idx"))
(DTypeSig true "recordFieldNames" (TyFun (TyCon "RecordInfo") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recordFieldNames" ((PCon "RecordInfo" PWild PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "fields")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupBuiltBy" false) (mem "lookupRecordByName" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "freshSubst" false) (mem "freshRecordRows" false) (mem "freshInferenceAuthvar" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "abstractFieldMsg" false) (mem "noMethodsHelp" false) (mem "ambiguousFieldDeclsMsg" false) (mem "existentialFieldReadMsg" false) (mem "fieldFixFrom" false) (mem "fieldNotInAllCtorsMsg" false) (mem "fieldPositionDiffersMsg" false) (mem "fieldTypeDiffersMsg" false) (mem "missingFieldMsg" false) (mem "repeatedFieldMsg" false) (mem "partialExistentialUpdateMsg" false) (mem "undeclaredFieldMsg" false) (mem "fieldOfFunctionMsg" false) (mem "unknownFieldMsg" false) (mem "unknownRecordMsg" false) (mem "updateMultiCtorMsg" false) (mem "variantUpdateBaseHelp" false) (mem "variantUpdateBaseMsg" false) (mem "variantUpdateOtherCtorMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "ppTypeHere" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelp" false) (mem "pushTypeErrorHelpFixAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "CtorFieldConflict" true) (mem "RecordInfo" true) (mem "RecordSubst" true))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "producedSlotCovariants" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "authSame" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "monoSameGiven" false) (mem "recordAuthCells" false) (mem "recordOwnerModule" false) (mem "recordResultMono" false) (mem "rowSame" false) (mem "substMono" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "recordCandInfo" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false) (mem "poisonMismatchVars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authIsTop" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "authvarId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "FieldAssign" true) (mem "Ident" true) (mem "Loc" false) (mem "NameRef" true) (mem "Ns" true) (mem "TabKey" true) (mem "TyConOrigin" true) (mem "identModule" false) (mem "identityName" false) (mem "mkIdent" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "headKeyIdent" false) (mem "headKeyDecl" false) (mem "headKeyDecl" false) (mem "spCandsOf" false) (mem "spRows" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedupBy" false) (mem "typoWithin" false) (mem "fieldsHelp" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "orElseOpt" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "head" false) (mem "findMap" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "isReservedCtor" false) (mem "mangledName" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "oGetCtors" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "fieldAssignNamePair" (TyFun (TyCon "FieldAssign") (TyTuple (TyCon "String") (TyCon "Unit"))))
(DFunDef false "fieldAssignNamePair" ((PCon "FieldAssign" (PVar "fn") PWild)) (ETuple (EVar "fn") (ELit LUnit)))
(DTypeSig true "assignedFieldNames" (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "assignedFieldNames" ((PVar "fields")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fa")) (EApp (EVar "fst") (EApp (EVar "fieldAssignNamePair") (EVar "fa"))))) (EVar "fields")))
(DTypeSig true "checkMissingFields" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Unit"))))))
(DFunDef false "checkMissingFields" ((PVar "mctx") (PVar "rname") (PVar "xs0") (PVar "supplied")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "fname") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EVar "supplied")) (EApp (EVar "go") (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TMissingField")) (EApp (EApp (EVar "missingFieldMsg") (EVar "fname")) (EVar "rname")))) (DoExpr (EApp (EVar "go") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "checkRepeatedFields" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit")))))
(DFunDef false "checkRepeatedFields" ((PVar "mctx") (PVar "rname") (PVar "fields0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "seen") (PCons (PCon "FieldAssign" (PVar "fname") (PVar "value")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EVar "seen")) (EBlock (DoLet false false (PVar "loc") (EMatch (EVar "value") (arm (PCon "ELoc" (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TRepeatedField")) (EVar "loc")) (EApp (EApp (EVar "repeatedFieldMsg") (EVar "fname")) (EVar "rname")))) (DoExpr (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "fname")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "fields0"))))
(DTypeSig true "stampedRecordHead" (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyCon "String"))))
(DFunDef false "stampedRecordHead" ((PVar "rname") (PVar "ri")) (EMatch (EApp (EVar "recordOwnerModule") (EVar "ri")) (arm (PCon "None") () (EVar "rname")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EVar "ownerQualifiedHead") (EVar "mid")) (EVar "rname")))))
(DTypeSig false "ownerQualifiedHead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ownerQualifiedHead" ((PVar "mid") (PVar "name")) (EIf (EApp (EVar "isReservedCtor") (EVar "name")) (EVar "name") (EIf (EVar "otherwise") (EApp (EApp (EVar "mangledName") (EVar "mid")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "inferFieldOfRecord" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "inferFieldOfRecord" ((PVar "dyn") (PVar "te") (PVar "rname") (PVar "ri") (PVar "fname")) (EBlock (DoLet false false (PVar "sr") (EApp (EApp (EVar "instantiateRecordShared") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "te")) (EApp (EVar "snd") (EVar "sr")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri"))) (arm (PCon "Some" (PVar "fm")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkFieldReadOpens") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rname")) (EVar "fname")) (EVar "ri")) (EVar "fm"))) (DoExpr (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EVar "fst") (EVar "sr"))) (EVar "fm"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unknownFieldFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "fname")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri"))))))))
(DTypeSig true "fieldTypeOf" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "fieldTypeOf" ((PVar "dyn") (PVar "known") (PVar "fname")) (ELet false (PVar "te") (EApp (EVar "normalize") (EVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconNameMono") (EVar "te"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EApp (EVar "lookupRecordForReceiver") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "te")) (EVar "name")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EApp (EVar "ownerDeclOfReceiver") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "te")) (EVar "fname")) (EApp (EApp (EVar "fieldOwnerNames") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "fname"))))))) (ELam ((PVar "ri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri")))) (ELam ((PVar "fm")) (ELet false (PTuple (PVar "sub") (PVar "own")) (EApp (EApp (EVar "instantiateRecordShared") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "ri")) (ELet false PWild (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "te")) (EVar "own")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EMethodRef "sub")) (EVar "fm")))))))))))))
(DTypeSig false "checkFieldReadOpens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "checkFieldReadOpens" ((PVar "mctx") (PVar "rname") (PVar "fname") (PCon "RecordInfo" PWild (PVar "authIds") PWild PWild PWild) (PVar "fm")) (EBlock (DoLet false false (PVar "hidden") (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")))) (EVar "authIds"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "hidden")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "onlyProduces") (EVar "mctx")) (EVar "hidden")) (EVar "fm")))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityExistentialScope")) (EApp (EApp (EVar "existentialFieldReadMsg") (EVar "rname")) (EVar "fname"))) (ELit LUnit)))))
(DTypeSig false "onlyProduces" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "onlyProduces" ((PVar "mctx") (PVar "ids") (PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "produced") (PVar "part")) (EMatch (EApp (EVar "normalize") (EVar "part")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "go") (EApp (EVar "not") (EVar "produced"))) (EVar "a")) (EBinOp "||" (EVar "produced") (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EApp (EVar "TEff") (EVar "row")))))) (EApp (EApp (EVar "go") (EVar "produced")) (EVar "b")))) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "produced")) (EVar "f")) (EMatch (EApp (EApp (EVar "producedSlotCovariants") (EVar "mctx")) (EVar "f")) (arm (PCons (PCon "True") PWild) () (EApp (EApp (EVar "go") (EVar "produced")) (EVar "x"))) (arm PWild () (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EVar "x"))))))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "produced")) (EVar "inner")) (EBinOp "||" (EVar "produced") (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EApp (EVar "TAuth") (EVar "q"))))))) (arm (PVar "other") () (EBinOp "||" (EVar "produced") (EApp (EVar "not") (EApp (EApp (EVar "mentionsAuthority") (EVar "ids")) (EVar "other"))))))))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "t"))))
(DTypeSig false "mentionsAuthority" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "mentionsAuthority" ((PVar "ids") (PVar "t")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EMethodRef "empty"))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "cells")))) (EVar "ids")))))
(DTypeSig true "fieldSelectionWellTyped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))
(DFunDef false "fieldSelectionWellTyped" ((PVar "mctx") (PVar "te") (PVar "rname") (PVar "ri") (PVar "fname") (PVar "ft")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "ctorFieldConflictHere") (EVar "mctx")) (EVar "te")) (EVar "rname")) (EVar "ri")) (EVar "fname")) (arm (PCon "None") () (EVar "ft")) (arm (PCon "Some" (PVar "conflict")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushCtorFieldConflict") (EVar "mctx")) (EVar "fname")) (EApp (EApp (EVar "optionOr") (EVar "rname")) (EApp (EVar "headTyconNameMono") (EVar "te")))) (EVar "conflict"))) (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))))
(DTypeSig false "ctorFieldConflictHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CtorFieldConflict"))))))))
(DFunDef false "ctorFieldConflictHere" ((PVar "mctx") (PVar "te") (PVar "rname") (PVar "ri") (PVar "fname")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconMono") (EVar "te"))) (ELam ((PVar "hk")) (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "hk")) (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri")))) (EApp (EApp (EApp (EApp (EVar "ctorFieldConflict") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "rname")) (EVar "None")))))
(DTypeSig false "ctorFieldConflict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CtorFieldConflict")))))))
(DFunDef false "ctorFieldConflict" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "rname")) (EMatch (EApp (EApp (EApp (EApp (EVar "ctorSiblingWithholdingName") (EVar "mctx")) (EApp (EVar "Some") (EVar "hk"))) (EVar "fname")) (EVar "rname")) (arm (PCon "Some" (PVar "sib")) () (EApp (EVar "Some") (EApp (EVar "CtorWithholds") (EVar "sib")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk")) (arm (PCon "Some" (PAs "ctors" (PCons PWild (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "held") (EApp (EApp (EApp (EApp (EVar "ctorFieldSlots") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "orElseOpt") (EApp (EVar "firstSlotDisagreement") (EVar "held"))) (EApp (EApp (EApp (EVar "firstTypeDisagreement") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "fname")) (EVar "held")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "ctorsOfHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorsOfHead" ((PVar "mctx") (PVar "hk")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ctorOracleKeyOf") (EApp (EVar "Some") (EVar "hk")))) (ELam ((PVar "tk")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "oGetCtors") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "tk"))) (ELam ((PVar "keys")) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "identityName")) (EVar "keys"))))))))
(DData Private "CtorFieldSlot" () ((variant "CtorFieldSlot" (ConNamed (field "ctor" (TyCon "String")) (field "index" (TyCon "Int")) (field "record" (TyCon "RecordInfo"))))) ())
(DTypeSig false "ctorFieldSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CtorFieldSlot")))))))
(DFunDef false "ctorFieldSlots" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "ctors")) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "ctorFieldSlot") (EVar "mctx")) (EVar "hk")) (EVar "fname"))) (EVar "ctors")))
(DTypeSig false "ctorFieldSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CtorFieldSlot")))))))
(DFunDef false "ctorFieldSlot" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ctorRecordOfType") (EVar "mctx")) (EVar "hk")) (EVar "k"))) (ELam ((PVar "ri")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "CtorFieldSlot") (EVar "k")) (EVar "i")) (EVar "ri")))) (EApp (EApp (EVar "elemIndex") (EVar "fname")) (EApp (EVar "recordFieldNames") (EVar "ri")))))))
(DTypeSig false "firstSlotDisagreement" (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyCon "CtorFieldConflict"))))
(DFunDef false "firstSlotDisagreement" ((PList)) (EVar "None"))
(DFunDef false "firstSlotDisagreement" ((PCons (PCon "CtorFieldSlot" (PVar "a") (PVar "i") PWild) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") (PVar "j"))) (EApp (EApp (EApp (EApp (EVar "CtorSlotsDiffer") (EVar "a")) (EVar "i")) (EVar "b")) (EVar "j")))) (EApp (EApp (EVar "slotOtherThan") (EVar "i")) (EVar "rest"))))
(DTypeSig false "slotOtherThan" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "slotOtherThan" ((PVar "i") (PVar "slots")) (EApp (EApp (EVar "findMap") (ELam ((PCon "CtorFieldSlot" (PVar "b") (PVar "j") PWild)) (EIf (EBinOp "/=" (EVar "j") (EVar "i")) (EApp (EVar "Some") (ETuple (EVar "b") (EVar "j"))) (EVar "None")))) (EVar "slots")))
(DTypeSig false "firstTypeDisagreement" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyCon "CtorFieldConflict"))))))
(DFunDef false "firstTypeDisagreement" ((PVar "_gctx") PWild (PList)) (EVar "None"))
(DFunDef false "firstTypeDisagreement" ((PVar "gctx") (PVar "fname") (PCons (PCon "CtorFieldSlot" (PVar "a") PWild (PVar "ra")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ra")))) (ELam ((PVar "ta")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeOtherThan") (EVar "gctx")) (EVar "fname")) (EVar "a")) (EVar "ra")) (EVar "ta")) (EVar "rest")))))
(DTypeSig false "typeOtherThan" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "CtorFieldSlot")) (TyApp (TyCon "Option") (TyCon "CtorFieldConflict")))))))))
(DFunDef false "typeOtherThan" ((PVar "gctx") (PVar "fname") (PVar "a") (PVar "ra") (PVar "ta") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PCon "CtorFieldSlot" (PVar "b") PWild (PVar "rb")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "rb"))) (arm (PCon "Some" (PVar "tb")) () (EBlock (DoLet false false (PCon "MethodInstantiationSubst" (PVar "tsub") (PVar "esub") (PVar "asub")) (EApp (EApp (EApp (EVar "paramRenaming") (EApp (EVar "recordResultMono") (EVar "rb"))) (EApp (EVar "recordResultMono") (EVar "ra"))) (EApp (EApp (EApp (EVar "MethodInstantiationSubst") (EListLit)) (EListLit)) (EListLit)))) (DoLet false false (PVar "tbOverA") (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "tsub")) (EVar "esub")) (EVar "asub")) (EVar "tb"))) (DoExpr (EIf (EApp (EApp (EVar "fieldTypeSame") (EVar "ta")) (EVar "tbOverA")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CtorTypesDiffer") (EVar "a")) (EVar "ta")) (EVar "b")) (EVar "tbOverA"))))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "paramRenaming" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "MethodInstantiationSubst") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "paramRenaming" ((PVar "from") (PVar "to") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "from")) (arm (PCon "TApp" (PVar "f1") (PVar "a1")) () (EMatch (EApp (EVar "normalize") (EVar "to")) (arm (PCon "TApp" (PVar "f2") (PVar "a2")) () (EApp (EApp (EApp (EVar "paramRenaming") (EVar "f1")) (EVar "f2")) (EApp (EApp (EApp (EVar "renameParam") (EApp (EVar "normalize") (EVar "a1"))) (EVar "a2")) (EVar "acc")))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc"))))
(DTypeSig false "renameParam" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "MethodInstantiationSubst") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "renameParam" ((PCon "TVar" (PVar "c")) (PVar "to") (PVar "acc")) (ERecordUpdate (EVar "acc") ((fa "misTypeSubst" (EBinOp "::" (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EVar "to")) (EFieldAccess (EVar "acc") "misTypeSubst"))))))
(DFunDef false "renameParam" ((PCon "TEff" (PCon "EffRow" (PList) (PCon "Some" (PVar "e1")))) (PCon "TEff" (PCon "EffRow" (PList) (PCon "Some" (PVar "e2")))) (PVar "acc")) (ERecordUpdate (EVar "acc") ((fa "misEffectSubst" (EBinOp "::" (ETuple (EApp (EVar "effvarId") (EVar "e1")) (EVar "e2")) (EFieldAccess (EVar "acc") "misEffectSubst"))))))
(DFunDef false "renameParam" ((PCon "TAuth" (PCon "AVar" (PVar "q1"))) (PCon "TAuth" (PVar "q2")) (PVar "acc")) (ERecordUpdate (EVar "acc") ((fa "misAuthSubst" (EBinOp "::" (ETuple (EApp (EVar "authvarId") (EVar "q1")) (EVar "q2")) (EFieldAccess (EVar "acc") "misAuthSubst"))))))
(DFunDef false "renameParam" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "fieldTypeSame" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "fieldTypeSame" ((PVar "x") (PVar "y")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "x")) (EApp (EVar "normalize") (EVar "y"))) (arm (PTuple (PCon "TFun" (PVar "a1") (PVar "r1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "r2") (PVar "b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "fieldTypeSame") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "rowSame") (EVar "r1")) (EVar "r2"))) (EApp (EApp (EVar "fieldTypeSame") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) () (EBinOp "&&" (EApp (EApp (EVar "fieldTypeSame") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "fieldTypeSame") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TEff" (PVar "r1")) (PCon "TEff" (PVar "r2"))) () (EApp (EApp (EVar "rowSame") (EVar "r1")) (EVar "r2"))) (arm (PTuple (PCon "TQual" (PVar "t1") (PVar "q1")) (PCon "TQual" (PVar "t2") (PVar "q2"))) () (EBinOp "&&" (EApp (EApp (EVar "fieldTypeSame") (EVar "t1")) (EVar "t2")) (EApp (EApp (EVar "authSame") (EVar "q1")) (EVar "q2")))) (arm (PTuple (PCon "TAuth" (PVar "q1")) (PCon "TAuth" (PVar "q2"))) () (EApp (EApp (EVar "authSame") (EVar "q1")) (EVar "q2"))) (arm (PTuple (PCon "TFun" PWild PWild PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TApp" PWild PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TEff" PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TAuth" PWild) PWild) () (EVar "False")) (arm (PTuple (PCon "TQual" (PVar "t1") (PVar "q1")) (PVar "b")) () (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "q1")) (EApp (EApp (EVar "fieldTypeSame") (EVar "t1")) (EVar "b")))) (arm (PTuple (PVar "a") (PCon "TQual" (PVar "t2") (PVar "q2"))) () (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "q2")) (EApp (EApp (EVar "fieldTypeSame") (EVar "a")) (EVar "t2")))) (arm (PTuple (PVar "a") (PVar "b")) () (EApp (EApp (EVar "monoSameGiven") (EVar "a")) (EVar "b")))))
(DTypeSig false "pushCtorFieldConflict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CtorFieldConflict") (TyCon "Unit"))))))
(DFunDef false "pushCtorFieldConflict" ((PVar "mctx") (PVar "fname") (PVar "tname") (PCon "CtorWithholds" (PVar "sib"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TFieldNotInAllCtors")) (EApp (EApp (EApp (EVar "fieldNotInAllCtorsMsg") (EVar "fname")) (EVar "tname")) (EVar "sib"))))
(DFunDef false "pushCtorFieldConflict" ((PVar "mctx") (PVar "fname") (PVar "tname") (PCon "CtorSlotsDiffer" (PVar "a") (PVar "i") (PVar "b") (PVar "j"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TFieldPositionDiffers")) (EApp (EApp (EApp (EApp (EVar "fieldPositionDiffersMsg") (EVar "fname")) (EVar "tname")) (ETuple (EVar "a") (EVar "i"))) (ETuple (EVar "b") (EVar "j")))))
(DFunDef false "pushCtorFieldConflict" ((PVar "mctx") (PVar "fname") (PVar "tname") (PCon "CtorTypesDiffer" (PVar "a") (PVar "ta") (PVar "b") (PVar "tb"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TFieldTypeDiffers")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fieldTypeDiffersMsg") (EVar "fname")) (EVar "tname")) (EVar "a")) (EVar "ta")) (EVar "b")) (EVar "tb"))))
(DTypeSig true "recordUpdateWellTyped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "recordUpdateWellTyped" ((PVar "mctx") (PVar "bt") (PVar "rname") (PVar "ri") (PVar "fn")) (EMatch (EApp (EVar "headTyconMono") (EVar "bt")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "hk")) () (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "hk")) (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri")))) (EMatch (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk")) (arm (PCon "Some" (PAs "ctors" (PCons PWild (PCons PWild PWild)))) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUpdateMultiCtor")) (EApp (EApp (EApp (EApp (EApp (EVar "updateMultiCtorMsg") (EVar "fn")) (EApp (EApp (EVar "optionOr") (EVar "rname")) (EApp (EVar "headTyconNameMono") (EVar "bt")))) (EVar "rname")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "fn")))) (EApp (EVar "recordFieldNames") (EVar "ri")))) (EVar "ctors")))) (arm PWild () (ELit LUnit))) (ELit LUnit)))))
(DTypeSig true "variantUpdateBase" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit"))))))))))
(DFunDef false "variantUpdateBase" ((PVar "env") (PVar "loc") (PVar "name") (PVar "cname") (PVar "origin") (PVar "ri") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "result") (EApp (EVar "recordResultMono") (EVar "ri"))) (DoExpr (EMatch (EApp (EVar "headTyconMono") (EVar "result")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "hk")) () (EMatch (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk")) (arm (PCon "Some" (PAs "ctors" (PCons PWild (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "built") (EApp (EApp (EVar "builtCtor") (EVar "env")) (EApp (EVar "stripLocE") (EVar "base")))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "cname"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "wanted")) (EBinOp "==" (EVar "built") (EVar "wanted"))) (ELit LUnit) (EMatch (ETuple (EVar "name") (EVar "built")) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PAs "ctor" (PCon "Ident" PWild PWild (PVar "other"))))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TVariantUpdateBase")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "variantUpdateOtherCtorMsg") (EVar "x")) (EVar "cname")) (EVar "other")) (EApp (EVar "identModule") (EVar "ctor"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TVariantUpdateBase")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "variantUpdateBaseMsg") (EVar "name")) (EVar "cname")) (EApp (EApp (EVar "optionOr") (EVar "cname")) (EApp (EVar "headTyconNameMono") (EVar "result")))) (EVar "ctors"))) (EApp (EApp (EApp (EVar "variantUpdateBaseHelp") (EVar "name")) (EVar "cname")) (EApp (EVar "firstFieldName") (EVar "fields")))) (EVar "None")))))))) (arm PWild () (ELit LUnit))))))))
(DTypeSig false "builtCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Ident")))))
(DFunDef false "builtCtor" ((PVar "env") (PCon "ERef" (PVar "x") (PCon "Local" (PVar "binder")))) (EMatch (EApp (EApp (EVar "lookupBuiltBy") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PTuple (PVar "bound") (PVar "ctor"))) ((GBool (EBinOp "==" (EVar "bound") (EVar "binder")))) (EApp (EVar "Some") (EVar "ctor"))) (arm PWild () (EVar "None"))))
(DFunDef false "builtCtor" ((PVar "env") (PCon "EVar" (PVar "x"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "lookupBuiltBy") (EVar "env")) (EVar "x"))))
(DFunDef false "builtCtor" (PWild PWild) (EVar "None"))
(DTypeSig false "fieldOwnerNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldOwnerNames" ((PVar "mctx") (PVar "fname")) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "fieldOwnerDeclares") (EVar "mctx")) (EVar "fname"))) (EApp (EApp (EVar "fieldOwnerReachFilter") (EVar "mctx")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fname")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value")))))))
(DTypeSig false "fieldOwnerDeclares" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fieldOwnerDeclares" ((PVar "mctx") (PVar "fname") (PVar "k")) (EApp (EApp (EDictApp "any") (EApp (EVar "fieldDeclReachable") (EVar "mctx"))) (EApp (EApp (EApp (EVar "keyFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "k"))))
(DTypeSig false "fieldOwnerReachFilter" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldOwnerReachFilter" ((PVar "mctx") (PVar "owners")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef") "value")) (ELit (LInt 0))) (EVar "owners") (EApp (EApp (EVar "filterList") (EApp (EVar "fieldOwnerReachable") (EVar "mctx"))) (EVar "owners"))))
(DTypeSig false "fieldOwnerReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "fieldOwnerReachable" ((PVar "mctx") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerModulesRef") "value")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "mids")) () (EApp (EApp (EVar "fieldOwnerAnyReachable") (EVar "mctx")) (EVar "mids")))))
(DTypeSig false "fieldOwnerAnyReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "fieldOwnerAnyReachable" ((PVar "mctx") (PVar "owners")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef") "value")))) (EVar "owners")))
(DTypeSig true "resolveFieldRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "resolveFieldRecord" ((PVar "mctx") (PVar "te") (PVar "fname")) (EMatch (EApp (EVar "headTyconNameMono") (EVar "te")) (arm (PCon "Some" (PVar "r")) () (EMatch (EApp (EApp (EApp (EVar "lookupRecordForReceiver") (EVar "mctx")) (EVar "te")) (EVar "r")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (ETuple (EVar "r") (EVar "ri")))) (arm (PCon "None") () (EIf (EApp (EApp (EApp (EVar "fieldsHiddenHere") (EVar "mctx")) (EApp (EApp (EVar "receiverTypeWord") (EVar "te")) (EVar "r"))) (EVar "r")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAbstractField")) (EApp (EApp (EVar "abstractFieldMsg") (EVar "r")) (EVar "fname")))) (DoExpr (EVar "None"))) (EApp (EApp (EApp (EVar "resolveFieldByOwners") (EVar "mctx")) (EVar "te")) (EVar "fname")))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "resolveFieldByOwners") (EVar "mctx")) (EVar "te")) (EVar "fname")))))
(DTypeSig false "fieldsHiddenHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fieldsHiddenHere" ((PVar "mctx") (PVar "word") (PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "word")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "abstractRecordTypesRef") "value")) (EBinOp "/=" (EVar "word") (EApp (EApp (EVar "typeTagOf") (EApp (EVar "OriginModule") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value"))) (EVar "r")))))
(DTypeSig false "lookupRecordForReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "lookupRecordForReceiver" ((PVar "mctx") (PVar "te") (PVar "r")) (EMatch (EApp (EApp (EApp (EVar "recordForReceiverIdent") (EVar "mctx")) (EVar "te")) (EVar "r")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "r"))) (ELam ((PVar "ri")) (EIf (EApp (EApp (EVar "recordOfOtherType") (EVar "te")) (EVar "ri")) (EVar "None") (EApp (EVar "Some") (EVar "ri"))))))))
(DTypeSig false "recordOfOtherType" (TyFun (TyCon "Mono") (TyFun (TyCon "RecordInfo") (TyCon "Bool"))))
(DFunDef false "recordOfOtherType" ((PVar "te") (PCon "RecordInfo" PWild PWild (PVar "res") PWild PWild)) (EMatch (ETuple (EApp (EVar "receiverTypeIdent") (EVar "te")) (EApp (EVar "receiverTypeIdent") (EVar "res"))) (arm (PTuple (PCon "Some" (PCon "Ident" PWild (PVar "wo") (PVar "wn"))) (PCon "Some" (PCon "Ident" PWild (PVar "ro") (PVar "rn")))) () (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "wn") (EVar "rn")) (EBinOp "==" (EVar "wo") (EVar "ro"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "recordForReceiverIdent" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "recordForReceiverIdent" ((PVar "mctx") (PVar "te") (PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "r")) (EApp (EVar "spRows") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (ELam ((PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "receiverTypeIdent") (EVar "te"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "recordCandForType") (EVar "ident")) (EVar "cs")))))))
(DTypeSig false "receiverTypeWord" (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "receiverTypeWord" ((PVar "te") (PVar "r")) (EMatch (EApp (EVar "headTyconMono") (EVar "te")) (arm (PCon "Some" (PVar "hk")) () (EApp (EVar "headKeyTag") (EVar "hk"))) (arm (PCon "None") () (EVar "r"))))
(DTypeSig false "receiverTypeIdent" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "receiverTypeIdent" ((PVar "te")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconMono") (EVar "te"))) (ELam ((PVar "hk")) (EApp (EVar "headKeyIdent") (EVar "hk")))))
(DTypeSig false "recordCandForType" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "Option") (TyCon "RecordInfo")))))
(DFunDef false "recordCandForType" ((PVar "want") (PVar "cands")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "ci") (PVar "tyName") (PVar "ri"))) (EIf (EApp (EApp (EApp (EVar "recordCandIsType") (EVar "want")) (EVar "ci")) (EVar "tyName")) (EApp (EVar "Some") (EVar "ri")) (EVar "None")))) (EVar "cands")))
(DTypeSig false "recordCandIsType" (TyFun (TyCon "Ident") (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "recordCandIsType" ((PCon "Ident" PWild (PVar "wio") (PVar "wname")) (PCon "Ident" PWild (PVar "cio") PWild) (PVar "tyName")) (EBinOp "&&" (EBinOp "==" (EVar "tyName") (EVar "wname")) (EBinOp "==" (EVar "cio") (EVar "wio"))))
(DTypeSig false "recordCandIsReceiverDecl" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "recordCandIsReceiverDecl" ((PVar "rk") (PTuple PWild (PVar "ri"))) (EBinOp "==" (EVar "rk") (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri")))))
(DTypeSig false "resolveFieldByOwners" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "resolveFieldByOwners" ((PVar "mctx") (PVar "te") (PVar "fname")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "fname"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ownerDeclOfReceiver") (EVar "mctx")) (EVar "te")) (EVar "fname")) (EVar "owners")) (arm (PCon "Some" (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm (PCon "None") () (EMatch (EVar "owners") (arm (PList) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushUndeclaredField") (EVar "mctx")) (EVar "fname")) (EApp (EVar "normalize") (EVar "te")))) (DoExpr (EVar "None")))) (arm PWild () (EMatch (EApp (EVar "normalize") (EVar "te")) (arm (PCon "TVar" PWild) () (EApp (EApp (EApp (EVar "resolveFieldUnknownReceiver") (EVar "mctx")) (EVar "fname")) (EVar "owners"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "resolveFieldOwnersNarrowed") (EVar "mctx")) (EVar "te")) (EVar "fname")) (EVar "owners")))))))))))
(DTypeSig false "pushUndeclaredField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "pushUndeclaredField" ((PVar "mctx") (PVar "fname") (PVar "te")) (EBlock (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "noOwnerFieldMsg") (EVar "mctx")) (EVar "fname")) (EVar "te"))) (DoExpr (EMatch (EVar "te") (arm (PCon "TFun" PWild PWild PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg"))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "te")) (EVar "te"))))) (arm (PCon "TVar" PWild) () (EMatch (EApp (EApp (EVar "suggestFieldInReach") (EVar "mctx")) (EVar "fname")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg")) (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "`?"))))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg")) (EApp (EVar "noMethodsHelp") (EVar "fname"))))))))
(DTypeSig false "suggestFieldInReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestFieldInReach" ((PVar "mctx") (PVar "fname")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "fname")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EMethodRef "min") (ELit (LInt 2))) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "fname")) (ELit (LInt 3)))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "omKeys") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value")) (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "typoWithin") (EVar "limit")) (EVar "fname")) (EVar "f")))))) (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "f"))))))) (ELam ((PVar "near")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "bestFieldCandidate") (EVar "fname")) (EVar "limit")) (EVar "near")) (EVar "None"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noOwnerFieldMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "noOwnerFieldMsg" ((PVar "mctx") (PVar "fname") (PAs "te" (PCon "TFun" PWild PWild PWild))) (EApp (EApp (EVar "fieldOfFunctionMsg") (EVar "fname")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))
(DFunDef false "noOwnerFieldMsg" ((PVar "mctx") (PVar "fname") (PVar "te")) (EApp (EApp (EVar "undeclaredFieldMsg") (EVar "fname")) (EApp (EApp (EVar "knownReceiver") (EVar "mctx")) (EVar "te"))))
(DTypeSig false "knownReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "knownReceiver" (PWild (PCon "TVar" PWild)) (EVar "None"))
(DFunDef false "knownReceiver" ((PVar "mctx") (PVar "te")) (EApp (EVar "Some") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))
(DTypeSig true "fieldReadWaits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fieldReadWaits" ((PVar "mctx") (PCon "TVar" PWild) (PVar "fname")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "fname"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "visibleFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "owners")) (arm (PList PWild) () (EVar "False")) (arm (PList) () (EBinOp ">" (EApp (EVar "listLen") (EVar "owners")) (ELit (LInt 1)))) (arm PWild () (EVar "True"))))))
(DFunDef false "fieldReadWaits" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "valueReadWaits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "valueReadWaits" ((PVar "mctx") (PCon "TVar" PWild)) (EMatch (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (ELit (LString "value"))) (arm (PList) () (EVar "False")) (arm PWild () (EVar "True"))))
(DFunDef false "valueReadWaits" (PWild PWild) (EVar "False"))
(DTypeSig true "receiverDeclaresField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "receiverDeclaresField" ((PVar "mctx") (PVar "te") (PVar "fname")) (EMatch (EApp (EApp (EVar "fieldOwnerNames") (EVar "mctx")) (EVar "fname")) (arm (PList) () (EVar "False")) (arm (PVar "owners") () (EMatch (EApp (EVar "headTyconMono") (EVar "te")) (arm (PCon "None") () (EVar "False")) (arm (PVar "rk") () (EApp (EApp (EDictApp "any") (EApp (EVar "recordCandIsReceiverDecl") (EVar "rk"))) (EApp (EApp (EApp (EVar "visibleFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "owners"))))))))
(DTypeSig false "resolveFieldUnknownReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "resolveFieldUnknownReceiver" ((PVar "mctx") (PVar "fname") (PVar "owners")) (EMatch (EApp (EApp (EApp (EVar "visibleFieldDecls") (EVar "mctx")) (EVar "fname")) (EVar "owners")) (arm (PList (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm (PList) () (EApp (EApp (EVar "refuseUnknownField") (EVar "mctx")) (EApp (EApp (EVar "undeclaredFieldMsg") (EVar "fname")) (EVar "None")))) (arm (PVar "cands") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAmbiguousField")) (EApp (EApp (EApp (EApp (EVar "ambiguousFieldDeclsMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "fname")) (EVar "owners")) (EVar "cands")))) (DoExpr (EVar "None"))))))
(DTypeSig false "visibleFieldDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "visibleFieldDecls" ((PVar "mctx") (PVar "fname") (PVar "owners")) (EApp (EApp (EVar "dedupBy") (EVar "fieldDeclTypeKey")) (EApp (EApp (EVar "fieldDeclReachFilter") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "keyFieldDecls") (EVar "mctx")) (EVar "fname"))) (EVar "owners")))))
(DTypeSig false "keyFieldDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "keyFieldDecls" ((PVar "mctx") (PVar "fname") (PVar "k")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EApp (EVar "recordFieldMap") (EApp (EVar "snd") (EVar "c")))))) (EApp (EApp (EVar "declsKeyed") (EVar "mctx")) (EVar "k"))))
(DTypeSig false "declsKeyed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "declsKeyed" ((PVar "mctx") (PVar "k")) (EMatch (EApp (EApp (EVar "spCandsOf") (EVar "k")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")) (arm (PList) () (EApp (EMethodRef "toList") (EApp (EApp (EVar "pairRecordByName") (EVar "mctx")) (EVar "k")))) (arm (PVar "cands") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "k") (EApp (EVar "recordCandInfo") (EVar "c"))))) (EVar "cands")))))
(DTypeSig false "fieldDeclReachFilter" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "fieldDeclReachFilter" ((PVar "mctx") (PVar "cands")) (EApp (EApp (EVar "filterList") (EApp (EVar "fieldDeclReachable") (EVar "mctx"))) (EVar "cands")))
(DTypeSig false "fieldDeclReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "fieldDeclReachable" ((PVar "mctx") (PTuple PWild (PVar "ri"))) (EMatch (EApp (EVar "recordOwnerModule") (EVar "ri")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "mid")) () (EBlock (DoLet false false (PVar "reach") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef") "value")) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "omSize") (EVar "reach")) (ELit (LInt 0))) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "reach"))))))))
(DTypeSig false "fieldDeclTypeKey" (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "String")))
(DFunDef false "fieldDeclTypeKey" ((PTuple (PVar "k") (PVar "ri"))) (EMatch (EApp (EVar "headTyconMono") (EApp (EVar "recordResultMono") (EVar "ri"))) (arm (PCon "Some" (PVar "hk")) () (EApp (EVar "headKeyTag") (EVar "hk"))) (arm (PCon "None") () (EVar "k"))))
(DTypeSig false "ownerDeclOfReceiver" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))))
(DFunDef false "ownerDeclOfReceiver" ((PVar "_mctx") PWild PWild (PList)) (EVar "None"))
(DFunDef false "ownerDeclOfReceiver" ((PVar "mctx") (PVar "te") (PVar "fname") (PVar "owners")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "receiverTypeIdent") (EVar "te"))) (ELam ((PVar "ident")) (ELet false (PVar "declaring") (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "ri"))) (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri"))))) (EApp (EApp (EApp (EVar "ownerDeclMatches") (EVar "mctx")) (EVar "ident")) (EVar "owners"))) (EMatch (EApp (EApp (EVar "dedupBy") (EVar "fieldDeclTypeKey")) (EVar "declaring")) (arm (PList (PTuple (PVar "k") (PVar "ri"))) () (EIf (EApp (EApp (EApp (EApp (EVar "narrowingBlockedByCtorSibling") (EVar "mctx")) (EApp (EVar "headTyconMono") (EVar "te"))) (EVar "fname")) (EVar "k")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "k") (EVar "ri"))))) (arm PWild () (EVar "None")))))))
(DTypeSig false "ownerDeclMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo")))))))
(DFunDef false "ownerDeclMatches" ((PVar "mctx") (PVar "ident") (PVar "owners")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "k") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EApp (EVar "spRows") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EApp (EVar "recordCandForType") (EVar "ident")) (EVar "cs")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "ri")) () (EBinOp "::" (ETuple (EVar "k") (EVar "ri")) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "owners"))))
(DTypeSig false "resolveFieldOwnersNarrowed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))))
(DFunDef false "resolveFieldOwnersNarrowed" ((PVar "mctx") (PVar "te") (PVar "fname") (PVar "owners")) (EBlock (DoLet false false (PVar "rk") (EApp (EVar "headTyconMono") (EVar "te"))) (DoLet false false (PVar "declaring") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "keyFieldDecls") (EVar "mctx")) (EVar "fname"))) (EVar "owners"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "dedupBy") (EVar "fieldDeclTypeKey")) (EApp (EApp (EVar "filterList") (EApp (EVar "recordCandIsReceiverDecl") (EVar "rk"))) (EVar "declaring")))) (DoExpr (EMatch (EVar "own") (arm (PList (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm PWild () (EMatch (EVar "te") (arm (PCon "TFun" PWild PWild PWild) () (EBlock (DoLet false false (PVar "refused") (EApp (EApp (EVar "refuseUnknownField") (EVar "mctx")) (EApp (EApp (EVar "fieldOfFunctionMsg") (EVar "fname")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "te")) (EVar "te"))) (DoExpr (EVar "refused")))) (arm PWild ((GBool (EApp (EVar "isSome") (EVar "rk")))) (EMatch (EApp (EApp (EDictApp "find") (EApp (EVar "sameSpelledRecord") (EVar "te"))) (EVar "declaring")) (arm (PCon "Some" (PVar "pair")) () (EApp (EVar "Some") (EVar "pair"))) (arm (PCon "None") () (EApp (EApp (EVar "refuseUnknownField") (EVar "mctx")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "te"))))))) (arm PWild () (EApp (EVar "head") (EApp (EApp (EVar "fieldDeclReachFilter") (EVar "mctx")) (EVar "declaring"))))))))))
(DTypeSig false "sameSpelledRecord" (TyFun (TyCon "Mono") (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "sameSpelledRecord" ((PVar "te") (PTuple PWild (PVar "ri"))) (EBinOp "==" (EApp (EVar "headTyconNameMono") (EVar "te")) (EApp (EVar "headTyconNameMono") (EApp (EVar "recordResultMono") (EVar "ri")))))
(DTypeSig false "refuseUnknownField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "refuseUnknownField" ((PVar "mctx") (PVar "msg")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownField")) (EVar "msg"))) (DoExpr (EVar "None"))))
(DTypeSig false "narrowingBlockedByCtorSibling" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "narrowingBlockedByCtorSibling" ((PVar "mctx") (PVar "rk") (PVar "fname") (PVar "survivorKey")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "ctorSiblingWithholdingName") (EVar "mctx")) (EVar "rk")) (EVar "fname")) (EVar "survivorKey"))))
(DTypeSig false "ctorSiblingWithholdingName" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "ctorSiblingWithholdingName" ((PVar "_mctx") (PCon "None") PWild PWild) (EVar "None"))
(DFunDef false "ctorSiblingWithholdingName" ((PVar "mctx") (PCon "Some" (PVar "hk")) (PVar "fname") (PVar "survivorKey")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "ctorsOfHead") (EVar "mctx")) (EVar "hk"))) (ELam ((PVar "ctors")) (EApp (EApp (EApp (EApp (EApp (EVar "firstCtorSiblingWithholding") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "survivorKey")) (EVar "ctors")))))
(DTypeSig false "ctorOracleKeyOf" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "ctorOracleKeyOf" ((PCon "None")) (EVar "None"))
(DFunDef false "ctorOracleKeyOf" ((PCon "Some" (PVar "hk"))) (EApp (EVar "headKeyDecl") (EVar "hk")))
(DTypeSig false "firstCtorSiblingWithholding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "firstCtorSiblingWithholding" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "skey") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "k") (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "skey")) (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EApp (EApp (EApp (EVar "ctorSiblingWithholds") (EVar "mctx")) (EVar "hk")) (EVar "fname")) (EVar "k")) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ctorSiblingWithholds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "ctorSiblingWithholds" ((PVar "mctx") (PVar "hk") (PVar "fname") (PVar "k")) (EMatch (EApp (EApp (EApp (EVar "ctorRecordOfType") (EVar "mctx")) (EVar "hk")) (EVar "k")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "isNone") (EApp (EApp (EVar "omLookup") (EVar "fname")) (EApp (EVar "recordFieldMap") (EVar "ri"))))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "ctorRecordOfType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "ctorRecordOfType" ((PVar "mctx") (PVar "hk") (PVar "k")) (EMatch (EApp (EApp (EApp (EVar "ctorRecordFromCompanion") (EVar "mctx")) (EVar "hk")) (EVar "k")) (arm (PCon "Some" (PVar "ri")) () (EApp (EVar "Some") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "k"))) (ELam ((PVar "ri")) (EIf (EApp (EApp (EVar "recordCandIsReceiverDecl") (EApp (EVar "Some") (EVar "hk"))) (ETuple (EVar "k") (EVar "ri"))) (EApp (EVar "Some") (EVar "ri")) (EVar "None")))))))
(DTypeSig false "ctorRecordFromCompanion" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeadKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "ctorRecordFromCompanion" ((PVar "mctx") (PVar "hk") (PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headKeyIdent") (EVar "hk"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "k")) (EApp (EVar "spRows") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (ELam ((PVar "cs")) (EApp (EApp (EVar "recordCandForType") (EVar "ident")) (EVar "cs")))))))
(DTypeSig false "pairRecordByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RecordInfo"))))))
(DFunDef false "pairRecordByName" ((PVar "mctx") (PVar "r")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ri")) (ETuple (EVar "r") (EVar "ri")))) (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "r"))))
(DTypeSig false "unknownFieldFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Mono"))))))
(DFunDef false "unknownFieldFresh" ((PVar "mctx") (PVar "fname") (PVar "rname") (PVar "declared")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushUnknownFieldMaybeSuggest") (EVar "mctx")) (EVar "fname")) (EVar "rname")) (EVar "declared"))) (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig true "pushUnknownFieldAssigned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "pushUnknownFieldAssigned" ((PVar "mctx") (PVar "fname") (PVar "rname") (PVar "declared")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname"))) (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "rname")) (EApp (EApp (EVar "suggestField") (EVar "fname")) (EVar "declared"))) (EVar "declared"))))
(DTypeSig false "pushUnknownFieldMaybeSuggest" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "pushUnknownFieldMaybeSuggest" ((PVar "mctx") (PVar "fname") (PVar "rname") (PVar "declared")) (EMatch (EApp (EApp (EVar "suggestField") (EVar "fname")) (EVar "declared")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TUnknownField")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname"))) (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "rname")) (EVar "None")) (EVar "declared")))) (arm (PCon "Some" (PVar "sug")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TUnknownField")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname"))) (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "rname")) (EApp (EVar "Some") (EVar "sug"))) (EVar "declared"))) (EApp (EApp (EApp (EVar "fieldFixFrom") (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "fname")) (EVar "sug"))))))
(DTypeSig false "suggestField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestField" ((PVar "fname") (PVar "declared")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "fname")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "bestFieldCandidate") (EVar "fname")) (ELit (LInt 2))) (EVar "declared")) (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bestFieldCandidate" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "bestFieldCandidate" ((PVar "fname") (PVar "lim") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EIf (EBinOp "==" (EVar "c") (EVar "fname")) (EApp (EApp (EVar "go") (EVar "cs")) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "typoWithin") (EVar "lim")) (EVar "fname")) (EVar "c")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EVar "go") (EVar "cs")) (EApp (EApp (EApp (EVar "keepBetterField") (EVar "c")) (EVar "d")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "cs")) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "keepBetterField" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "keepBetterField" ((PVar "c") (PVar "d") (PCon "None")) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))))
(DFunDef false "keepBetterField" ((PVar "c") (PVar "d") (PCon "Some" (PTuple (PVar "bc") (PVar "bd")))) (EIf (EBinOp "||" (EBinOp "<" (EVar "d") (EVar "bd")) (EBinOp "&&" (EBinOp "==" (EVar "d") (EVar "bd")) (EBinOp "<" (EVar "c") (EVar "bc")))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))) (EApp (EVar "Some") (ETuple (EVar "bc") (EVar "bd")))))
(DTypeSig true "unknownRecordFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "unknownRecordFresh" ((PVar "mctx") (PVar "name")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TUnknownRecord")) (EApp (EVar "unknownRecordMsg") (EVar "name")))) (DoExpr (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig true "firstFieldName" (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "firstFieldName" ((PList)) (EVar "None"))
(DFunDef false "firstFieldName" ((PCons (PCon "FieldAssign" (PVar "fn") PWild) PWild)) (EApp (EVar "Some") (EVar "fn")))
(DTypeSig false "instantiateRecordShared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RecordInfo") (TyTuple (TyCon "RecordSubst") (TyCon "Mono")))))
(DFunDef false "instantiateRecordShared" ((PVar "mctx")) (EApp (EApp (EVar "instantiateRecordAt") (EVar "mctx")) (EApp (EVar "sharedAuthority") (EVar "mctx"))))
(DTypeSig true "instantiateRecordPacking" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RecordInfo") (TyTuple (TyCon "RecordSubst") (TyCon "Mono")))))
(DFunDef false "instantiateRecordPacking" ((PVar "mctx")) (EApp (EApp (EVar "instantiateRecordAt") (EVar "mctx")) (ELam ((PVar "id") (PVar "source")) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EVar "source"))))))
(DTypeSig false "instantiateRecordAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority"))) (TyFun (TyCon "RecordInfo") (TyTuple (TyCon "RecordSubst") (TyCon "Mono"))))))
(DFunDef false "instantiateRecordAt" ((PVar "mctx") (PVar "authorityOf") (PCon "RecordInfo" (PVar "paramIds") (PVar "authIds") (PVar "result") (PVar "fields") PWild)) (EBlock (DoLet false false (PVar "subst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "paramIds"))) (DoLet false false (PVar "esub") (EApp (EApp (EVar "freshRecordRows") (EVar "mctx")) (EVar "result"))) (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "recordAuthCells") (EVar "authIds")) (EVar "result")) (EVar "fields"))) (DoLet false false (PVar "asub") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EApp (EApp (EVar "authorityOf") (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))))) (EVar "authIds"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "RecordSubst") (EVar "subst")) (EVar "esub")) (EVar "asub")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "result"))))))
(DData Public "RecordUpdateAt" () ((variant "RecordUpdateAt" (ConNamed (field "ruFields" (TyCon "RecordSubst")) (field "ruBase" (TyCon "Mono")) (field "ruResult" (TyCon "Mono"))))) ())
(DTypeSig true "instantiateRecordUpdate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "RecordUpdateAt"))))))
(DFunDef false "instantiateRecordUpdate" ((PVar "mctx") (PVar "rname") (PCon "RecordInfo" (PVar "paramIds") (PVar "authIds") (PVar "result") (PVar "fields") PWild) (PVar "assigned")) (EBlock (DoLet false false (PVar "subst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "paramIds"))) (DoLet false false (PVar "esub") (EApp (EApp (EVar "freshRecordRows") (EVar "mctx")) (EVar "result"))) (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "recordAuthCells") (EVar "authIds")) (EVar "result")) (EVar "fields"))) (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EBlock (DoLet false false (PTuple (PVar "old") (PVar "new")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "updateAuthority") (EVar "mctx")) (EVar "rname")) (EVar "fields")) (EVar "assigned")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))) (DoExpr (ETuple (ETuple (EVar "id") (EVar "old")) (ETuple (EVar "id") (EVar "new"))))))) (EVar "authIds"))) (DoLet false true (PVar "resultAt") (ELam ((PVar "asub")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "result")))) (DoLet false false (PVar "assignedSub") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "pairs"))) (DoExpr (ERecordCreate "RecordUpdateAt" ((fa "ruFields" (EApp (EApp (EApp (EVar "RecordSubst") (EVar "subst")) (EVar "esub")) (EVar "assignedSub"))) (fa "ruBase" (EApp (EVar "resultAt") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "pairs")))) (fa "ruResult" (EApp (EVar "resultAt") (EVar "assignedSub"))))))))
(DTypeSig false "updateAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "Authority") (TyCon "Authority")))))))))
(DFunDef false "updateAuthority" ((PVar "mctx") (PVar "rname") (PVar "fields") (PVar "assigned") (PVar "id") (PVar "source")) (EBlock (DoLet false false (PVar "mentioning") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EApp (EApp (EVar "authCellsIn") (EApp (EVar "snd") (EVar "f"))) (EVar "Map.empty"))))) (EVar "fields")))) (DoLet false false (PVar "replaced") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "assigned")))) (EVar "mentioning"))) (DoLet false true (PVar "fresh") (ELam (PWild) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EVar "source"))))) (DoLet false true (PVar "shared") (ELam ((PVar "auth")) (ETuple (EVar "auth") (EVar "auth")))) (DoLet false false (PVar "existential") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "replaced")) (EApp (EVar "shared") (EApp (EApp (EApp (EVar "sharedAuthority") (EVar "mctx")) (EVar "id")) (EVar "source"))) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "replaced")) (EApp (EVar "listLen") (EVar "mentioning"))) (ETuple (EApp (EVar "fresh") (ELit LUnit)) (EApp (EVar "fresh") (ELit LUnit))) (EBlock (DoExpr (EIf (EVar "existential") (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityExistentialScope")) (EApp (EApp (EVar "partialExistentialUpdateMsg") (EVar "rname")) (EVar "mentioning"))) (ELit LUnit))) (DoExpr (EApp (EVar "shared") (EApp (EVar "fresh") (ELit LUnit))))))))))
(DTypeSig false "sharedAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority")))))
(DFunDef false "sharedAuthority" ((PVar "mctx") (PVar "id") (PVar "source")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")) (EMatch (EVar "source") (arm (PCon "Some" (PVar "cell")) () (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))) (arm (PCon "None") () (EApp (EVar "authTop") (EVar "PUnit")))) (EIf (EVar "otherwise") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EVar "source"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "substRecordField" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "substRecordField" ((PVar "gctx") (PCon "RecordSubst" (PVar "subst") (PVar "esub") (PVar "asub")) (PVar "fm")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "fm")))
(DTypeSig true "recordFieldMap" (TyFun (TyCon "RecordInfo") (TyApp (TyCon "OrdMap") (TyCon "Mono"))))
(DFunDef false "recordFieldMap" ((PCon "RecordInfo" PWild PWild PWild PWild (PVar "idx"))) (EVar "idx"))
(DTypeSig true "recordFieldNames" (TyFun (TyCon "RecordInfo") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recordFieldNames" ((PCon "RecordInfo" PWild PWild PWild (PVar "fields") PWild)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "fields")))
