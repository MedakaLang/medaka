# META
source_lines=399
stages=DESUGAR,MARK
# SOURCE
-- `ClassEnv` (`CE`), the interfaces of the graph: a row per declaration, built once from the
-- syntax, and the reads of it at a module's ordinal.
--
-- Spec: DICT section 8 (identity-keyed tables).
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_diag` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_types.{GraphCtx(..)}
import types.tc_param_kinds.{
  padAnns, kindOfParams, KindReads(..), constraintHeadsIn, kindHasArrow,
  kindHeadOf, declKindEntriesIn, declKindsReadKnown, headKindsIn, kindsEq,
  declGradedScope, ifaceParamKindsDecl
}
import types.tc_decl_envs.{
  CeRow(..), ClassEnv(..), DeclEnvModule(..), Kind(..), CeMethod(..),
  MethodTy(..)
}
import types.tc_env.{
  ifaceTabKey, declEnvVisibleAt, tabNameIndexOnto, kindPublicDataDecl
}
import frontend.ast.{
  Decl(..), IfaceMethod(..), KindAnn(..), Loc(..), Super(..), TabKey(..),
  TyConOrigin(..)
}
import types.repr.{IfaceRef(..)}
import support.name_index.{niFromPairs, niLookup}
import support.ordmap.{
  OrdMap,
}
import list.{
  mapWithIndex,
}
import support.util.{
  allList,
  anyList,
  filterList,
  isEmptyL,
  listLen,
  reverseL,
  zipL,
}
import types.registry.{
  regInsertK, RegKey, regKeyOfTab, regKeyRender, regLookupK
}

-- The type parameters and direct supers of one interface, by identity.
export
superLookup : GraphCtx -> IfaceRef -> Option (List String, List Super)
superLookup gctx ir =
  let key = regKeyOfTab (ifaceTabKey ir.irOrigin ir.irName)
  map
    (row => (ceRowTyparams row, ceRowSupers row))
    (ceLookupGraph key gctx.declEnvsRef.value.deIfaces)

export
ceRowOfIface : ClassEnv -> IfaceRef -> Option CeRow
ceRowOfIface ce iface =
  ceLookupGraph (regKeyOfTab (ifaceTabKey iface.irOrigin iface.irName)) ce

-- ═══ THE `CE` REGISTRY — CE-BLOCK-BEGIN (its data declarations are in compiler/types/tc_types.mdk) ═══

ceRowKey : CeRow -> RegKey
ceRowKey (CeRow k _ _ _ _ _ _ _ _) = k

export
ceRowOrd : CeRow -> Int
ceRowOrd (CeRow _ o _ _ _ _ _ _ _) = o

export
ceRowIface : CeRow -> IfaceRef
ceRowIface (CeRow _ _ ir _ _ _ _ _ _) = ir

export
ceRowTyparams : CeRow -> List String
ceRowTyparams (CeRow _ _ _ tp _ _ _ _ _) = tp

export
ceRowMethods : CeRow -> List CeMethod
ceRowMethods (CeRow _ _ _ _ ms _ _ _ _) = ms

export
ceRowSupers : CeRow -> List Super
ceRowSupers (CeRow _ _ _ _ _ sups _ _ _) = sups

export
ceRowParamKinds : CeRow -> List (List Kind)
ceRowParamKinds (CeRow _ _ _ _ _ _ pk _ _) = pk

export
ceRowRequired : CeRow -> List String
ceRowRequired (CeRow _ _ _ _ _ _ _ req _) = req

export
ceRowLoc : CeRow -> Option Loc
ceRowLoc (CeRow _ _ _ _ _ _ _ _ l) = l

export
classEnvFinish : ClassEnv -> ClassEnv
classEnvFinish env = ClassEnv { env | ceRows = reverseL env.ceRows }

-- [known] is the kind table the heads outside each module answer from, and
-- [knownIndex] its name index (`tabNameIndex`): extended by a module's own heads, it
-- need not be rebuilt over every head before it.
export
buildClassEnvGo : GraphCtx ->
  List (TabKey, List Kind) ->
  OrdMap (List (TabKey, List Kind)) ->
  List DeclEnvModule ->
  ClassEnv ->
  ClassEnv
buildClassEnvGo gctx known knownIndex xs0 env0 = go xs0 env0
  where
    go [] env = env
    go (m :: rest) env =
      let rows = match classEnvDeclFacts m.demDecls
        [] => []
        facts => classEnvModuleRows gctx known knownIndex m env facts
      go rest (ceAddRows rows env)

-- One module's interface rows, each built against the rows before it.  A
-- parameter's kind may follow from a head of the module or from another of
-- its interfaces (`ifaceParamKindsDecl`); where an interface names one
-- declared at or after it, the rows are built again against the last
-- round's until no kind changes.
classEnvModuleRows : GraphCtx ->
  List (TabKey, List Kind) ->
  OrdMap (List (TabKey, List Kind)) ->
  DeclEnvModule ->
  ClassEnv ->
  List IfaceFacts ->
  List CeRow
classEnvModuleRows gctx known knownIndex m env facts =
  let heads =
    headKindsIn (tabNameIndexOnto (ownKindEntries gctx known m) knownIndex)
  let readsIn =
    ce => KindReads {
      krSlots = heads,
      krHeads = heads,
      krIfaces = ceParamKindsAt m.demOrd ce,
    }
  let roundOf =
    rows => classEnvRowsOf gctx readsIn m.demOrd (ceAddRows rows env) facts
  let first = roundOf []
  if refersAhead facts then
    classEnvRowsFix roundOf (listLen facts) first
  else
    first

-- The kinds of [m]'s own heads.  Where every head is public and none reads
-- the heads before it, they are the memo of its public ones, solved as
-- `declEnvRowKindEntries` would solve them; with no heads before it, none
-- can be read.
ownKindEntries : GraphCtx ->
  List (TabKey, List Kind) ->
  DeclEnvModule ->
  List (TabKey, List Kind)
ownKindEntries gctx known m =
  if allList
      (d => isNone (kindHeadOf gctx True d) || kindPublicDataDecl d)
      m.demDecls
    && (isEmptyL known
      || not (anyList (e => anyList kindHasArrow (snd e)) known)
        && not (declKindsReadKnown gctx m.demDecls)) then
    m.demKindEntries
  else
    declKindEntriesIn gctx known m.demDecls

-- Whether an interface of [facts] names, in its `requires` or in a method's
-- constraint, one declared at or after it.
refersAhead : List IfaceFacts -> Bool
refersAhead facts = go 0 facts
  where
    -- Of two declarations of a name the last place stands: it is the one a reader of
    -- the name is before.
    places =
      niFromPairs (mapWithIndex (i (f : IfaceFacts) => (f.name, i)) facts)
    go _ [] = False
    go i ((IfaceFacts { methods, supers, ... }) :: rest) =
      let ahead h = option False (>= i) (niLookup h places)
      anyList (s => ahead s.superHead) supers
        || anyList
          ((IfaceMethod _ mty _ _) => anyList ahead (constraintHeadsIn mty))
          methods
        || go (i + 1) rest

classEnvRowsFix : (List CeRow -> List CeRow) -> Int -> List CeRow -> List CeRow
classEnvRowsFix roundOf fuel rows
  | fuel <= 0 || not (anyList ceRowHasConstructorParam rows) = rows
  | otherwise =
    let next = roundOf rows
    if sameCeRowKinds rows next then
      next
    else
      classEnvRowsFix roundOf (fuel - 1) next

ceRowHasConstructorParam : CeRow -> Bool
ceRowHasConstructorParam r =
  anyList (slots => kindHasArrow (kindOfParams slots)) (ceRowParamKinds r)

sameCeRowKinds : List CeRow -> List CeRow -> Bool
sameCeRowKinds (a :: as2) (b :: bs) =
  allList
      (pair => kindsEq (fst pair) (snd pair))
      (zipL (ceRowParamKinds a) (ceRowParamKinds b))
    && sameCeRowKinds as2 bs
sameCeRowKinds [] [] = True
sameCeRowKinds _ _ = False

-- Each parameter's kind of the interface [o]/[n] as a reader at ordinal [cur]
-- sees it, `None` for an interface it does not see.
export
ceParamKindsAt : Int -> ClassEnv -> TyConOrigin -> String -> Option (List Kind)
ceParamKindsAt cur ce o n =
  map
    (row => map kindOfParams (ceRowParamKinds row))
    (ceLookupAt (regKeyOfTab (ifaceTabKey o n)) cur ce)

-- What one interface declaration gives its row (`classEnvRowsOf`).
public export data IfaceFacts = IfaceFacts {
  name : String,
  typarams : List String,
  kinds : List (Option KindAnn),
  methods : List IfaceMethod,
  supers : List Super,
  origin : TyConOrigin,
  nameLoc : Option Loc,
}

export
classEnvDeclFacts : List Decl -> List IfaceFacts
classEnvDeclFacts prog = flatMap classEnvDeclFact prog

classEnvDeclFact : Decl -> List IfaceFacts
classEnvDeclFact (DAttrib _ d) = classEnvDeclFact d
classEnvDeclFact (DInterface { name, typarams, typaramKinds, supers, methods, ifaceOrigin, ifaceNameLoc, ... }) = [
  IfaceFacts name typarams typaramKinds methods supers ifaceOrigin ifaceNameLoc,
]
classEnvDeclFact _ = []

-- Each row read against [ce] with the rows before it added.
classEnvRowsOf : GraphCtx ->
  (ClassEnv -> KindReads) ->
  Int ->
  ClassEnv ->
  List IfaceFacts ->
  List CeRow
classEnvRowsOf gctx readsIn ord ce0 xs0 = go ce0 xs0
  where
    go _ [] = []
    go ce ((IfaceFacts name typarams kinds methods supers o loc) :: rest) =
      let reads = readsIn ce
      let scope = declGradedScope gctx typarams kinds
      let row =
        CeRow
          (regKeyOfTab (ifaceTabKey o name))
          ord
          IfaceRef {
            irName = name,
            irOrigin = o,
          }
          typarams
          (map (ceMethodOf scope) methods)
          supers
          (map
            (pa =>
              ifaceParamKindsDecl gctx reads (snd pa) (fst pa) supers methods)
            (zipL typarams (padAnns typarams kinds)))
          (requiredMethodNames methods)
          loc
      row :: go (ceInsertRow row ce) rest

ceMethodOf : List (String, List Kind) -> IfaceMethod -> CeMethod
ceMethodOf scope (IfaceMethod n ty _ _) =
  CeMethod { cmName = n, cmType = ty, cmScope = scope }

ceAddRows : List CeRow -> ClassEnv -> ClassEnv
ceAddRows rows env = fold (acc r => ceInsertRow r acc) env rows

ceInsertRow : CeRow -> ClassEnv -> ClassEnv
ceInsertRow r env = ClassEnv { env |
  ceRows = r :: env.ceRows,
  ceByKey = regInsertK (ceRowKey r) r env.ceByKey,
}

-- The interface of identity [key], if the module at ordinal [cur] sees it.  A reader for a
-- module comes through here or through `ceRowsVisibleAt` and `ceRowsOwnedBy`: one that read
-- `ceByKey` itself would skip `declEnvVisibleAt` and see the interfaces of later modules.
export
ceLookupAt : RegKey -> Int -> ClassEnv -> Option CeRow
ceLookupAt key cur env = do
  r <- regLookupK key env.ceByKey
  if declEnvVisibleAt cur (ceRowOrd r) then Some r else None

-- An interface named by a RESOLVED reference: the reference's origin was bound by
-- resolve at a site that could see the declaration, so no ordinal filter applies.
-- Reached from the superclass closure, whose seeds are resolved predicate
-- interfaces and whose edges are `Super` occurrences stamped by resolve.
ceLookupGraph : RegKey -> ClassEnv -> Option CeRow
ceLookupGraph key env = regLookupK key env.ceByKey

-- ── the two reads of a set of rows ────────────────────────────────────────
-- `ceRowsVisibleAt` gives the rows of the prelude, of every earlier module and of the
-- reader: what `checkInterfaceCycles` needs, since a cycle may close through an imported
-- superinterface.  `ceRowsOwnedBy` gives the reader's own: what `checkPhantomMethods`
-- needs, since the wider set would report an imported interface's phantom method once
-- for each importing module.
export
ceRowsVisibleAt : Int -> ClassEnv -> List CeRow
ceRowsVisibleAt cur env =
  filterList (r => declEnvVisibleAt cur (ceRowOrd r)) env.ceRows

export
ceRowsOwnedBy : Int -> ClassEnv -> List CeRow
ceRowsOwnedBy cur env = filterList (r => ceRowOrd r == cur) env.ceRows

-- Slot [i]'s declared kind signature for interface [key], at the reading
-- module's ordinal.  `ceRowParamKinds` is POSITIONAL with the interface's type parameters and
-- holds each parameter's resolved slot kinds (`ifaceParamKindsDecl`).  An
-- out-of-range slot ABSTAINS
-- (`None`): the wrong number of interface arguments is `reportIfaceArity`'s error.
export
ceSlotKindsAt : RegKey -> Int -> Int -> ClassEnv -> Option (List Kind)
ceSlotKindsAt key cur i env = do
  r <- ceLookupAt key cur env
  nthKindList i (ceRowParamKinds r)

-- Interface [key]'s REQUIRED-method names at the reading module's
-- ordinal — the one source of required-method names for impl completeness; no
-- registry lookup or bare first-match scan stands beside it.
--
-- It goes through `ceLookupAt`: a read of `ceByKey` of its own would skip
-- `declEnvVisibleAt` and see interfaces of later modules.
--
-- `None` means that no interface of that identity is visible, and `implCompletenessMsgsOfMap`
-- then reports nothing: resolve has rejected an `impl` whose interface is not in scope.
export
ceRequiredAt : RegKey -> Int -> ClassEnv -> Option (List String)
ceRequiredAt key cur env = map ceRowRequired (ceLookupAt key cur env)

nthKindList : Int -> List (List Kind) -> Option (List Kind)
nthKindList _ [] = None
nthKindList i (k :: rest)
  | i == 0 = Some k
  | otherwise = nthKindList (i - 1) rest

export
ceRowMethodNames : CeRow -> List String
ceRowMethodNames r = map (m => m.cmName) (ceRowMethods r)

-- the names of an interface's REQUIRED methods (those whose merged IfaceMethod
-- carries NO default body).  This is called once per interface at
-- `CeRow` construction (`classEnvRowsOf`) rather than once per impl-check, and it is
-- a pure computation, so nothing stores it.
requiredMethodNames : List IfaceMethod -> List String
requiredMethodNames [] = []
requiredMethodNames ((IfaceMethod n _ None _) :: rest) =
  n :: requiredMethodNames rest
requiredMethodNames ((IfaceMethod _ _ (Some _) _) :: rest) =
  requiredMethodNames rest

export
ceRowIfaceName : CeRow -> String
ceRowIfaceName r = match ceRowIface r
  IfaceRef { irName = n, ... } => n

-- The visited-set identity, rendered once.  `regKeyRender` is `RegKey`'s own
-- collision-free renderer, so two same-spelled interfaces in unrelated modules
-- get DIFFERENT set members — which is the whole point of the re-key.
export
ceRowDoneKey : CeRow -> String
ceRowDoneKey r = regKeyRender (ceRowKey r)

-- ── CE-BLOCK-END ─────────────────────────────────────────────────

-- Resolve an impl body's declared method type from the identity-keyed class row at
-- this module's ordinal.  The row owns the interface typarams and keeps each raw Ty
-- beside its graded scope, so the body cannot be checked under another interface's
-- same-spelled method.  Reading through ceLookupAt retains declaration visibility and
-- avoids a whole-program scan per impl method.
export
ceMethodTyAt : IfaceRef -> String -> Int -> ClassEnv -> Option MethodTy
ceMethodTyAt iface mname cur ce =
  let key = regKeyOfTab (ifaceTabKey iface.irOrigin iface.irName)
  do
    row <- ceLookupAt key cur ce
    ceMethodTyIn (ceRowTyparams row) mname (ceRowMethods row)

ceMethodTyIn : List String -> String -> List CeMethod -> Option MethodTy
ceMethodTyIn typarams mname xs0 = go xs0
  where
    go [] = None
    go (m :: rest)
      | m.cmName == mname = Some MethodTy {
        mtTyparams = typarams,
        mtType = m.cmType,
        mtScope = m.cmScope,
      }
      | otherwise = go rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "padAnns" false) (mem "kindOfParams" false) (mem "KindReads" true) (mem "constraintHeadsIn" false) (mem "kindHasArrow" false) (mem "kindHeadOf" false) (mem "declKindEntriesIn" false) (mem "declKindsReadKnown" false) (mem "headKindsIn" false) (mem "kindsEq" false) (mem "declGradedScope" false) (mem "ifaceParamKindsDecl" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "CeRow" true) (mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "Kind" true) (mem "CeMethod" true) (mem "MethodTy" true))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "declEnvVisibleAt" false) (mem "tabNameIndexOnto" false) (mem "kindPublicDataDecl" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Loc" true) (mem "Super" true) (mem "TabKey" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false) (mem "niLookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "listLen" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regInsertK" false) (mem "RegKey" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "regLookupK" false))))
(DTypeSig true "superLookup" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Super")))))))
(DFunDef false "superLookup" ((PVar "gctx") (PVar "ir")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ceRowTyparams") (EVar "row")) (EApp (EVar "ceRowSupers") (EVar "row"))))) (EApp (EApp (EVar "ceLookupGraph") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces"))))))
(DTypeSig true "ceRowOfIface" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceRowOfIface" ((PVar "ce") (PVar "iface")) (EApp (EApp (EVar "ceLookupGraph") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EVar "ce")))
(DTypeSig false "ceRowKey" (TyFun (TyCon "CeRow") (TyCon "RegKey")))
(DFunDef false "ceRowKey" ((PCon "CeRow" (PVar "k") PWild PWild PWild PWild PWild PWild PWild PWild)) (EVar "k"))
(DTypeSig true "ceRowOrd" (TyFun (TyCon "CeRow") (TyCon "Int")))
(DFunDef false "ceRowOrd" ((PCon "CeRow" PWild (PVar "o") PWild PWild PWild PWild PWild PWild PWild)) (EVar "o"))
(DTypeSig true "ceRowIface" (TyFun (TyCon "CeRow") (TyCon "IfaceRef")))
(DFunDef false "ceRowIface" ((PCon "CeRow" PWild PWild (PVar "ir") PWild PWild PWild PWild PWild PWild)) (EVar "ir"))
(DTypeSig true "ceRowTyparams" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowTyparams" ((PCon "CeRow" PWild PWild PWild (PVar "tp") PWild PWild PWild PWild PWild)) (EVar "tp"))
(DTypeSig true "ceRowMethods" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "CeMethod"))))
(DFunDef false "ceRowMethods" ((PCon "CeRow" PWild PWild PWild PWild (PVar "ms") PWild PWild PWild PWild)) (EVar "ms"))
(DTypeSig true "ceRowSupers" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "Super"))))
(DFunDef false "ceRowSupers" ((PCon "CeRow" PWild PWild PWild PWild PWild (PVar "sups") PWild PWild PWild)) (EVar "sups"))
(DTypeSig true "ceRowParamKinds" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ceRowParamKinds" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild (PVar "pk") PWild PWild)) (EVar "pk"))
(DTypeSig true "ceRowRequired" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowRequired" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild (PVar "req") PWild)) (EVar "req"))
(DTypeSig true "ceRowLoc" (TyFun (TyCon "CeRow") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "ceRowLoc" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "classEnvFinish" (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))
(DFunDef false "classEnvFinish" ((PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ceRows"))))))
(DTypeSig true "buildClassEnvGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))))))
(DFunDef false "buildClassEnvGo" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "rows") (EMatch (EApp (EVar "classEnvDeclFacts") (EFieldAccess (EVar "m") "demDecls")) (arm (PList) () (EListLit)) (arm (PVar "facts") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "classEnvModuleRows") (EVar "gctx")) (EVar "known")) (EVar "knownIndex")) (EVar "m")) (EVar "env")) (EVar "facts"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "classEnvModuleRows" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "IfaceFacts")) (TyApp (TyCon "List") (TyCon "CeRow")))))))))
(DFunDef false "classEnvModuleRows" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "m") (PVar "env") (PVar "facts")) (EBlock (DoLet false false (PVar "heads") (EApp (EVar "headKindsIn") (EApp (EApp (EVar "tabNameIndexOnto") (EApp (EApp (EApp (EVar "ownKindEntries") (EVar "gctx")) (EVar "known")) (EVar "m"))) (EVar "knownIndex")))) (DoLet false false (PVar "readsIn") (ELam ((PVar "ce")) (ERecordCreate "KindReads" ((fa "krSlots" (EVar "heads")) (fa "krHeads" (EVar "heads")) (fa "krIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EFieldAccess (EVar "m") "demOrd")) (EVar "ce"))))))) (DoLet false false (PVar "roundOf") (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "classEnvRowsOf") (EVar "gctx")) (EVar "readsIn")) (EFieldAccess (EVar "m") "demOrd")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env"))) (EVar "facts")))) (DoLet false false (PVar "first") (EApp (EVar "roundOf") (EListLit))) (DoExpr (EIf (EApp (EVar "refersAhead") (EVar "facts")) (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EApp (EVar "listLen") (EVar "facts"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "ownKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ownKindEntries" ((PVar "gctx") (PVar "known") (PVar "m")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EVar "True")) (EVar "d"))) (EApp (EVar "kindPublicDataDecl") (EVar "d"))))) (EFieldAccess (EVar "m") "demDecls")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "known")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known"))) (EApp (EVar "not") (EApp (EApp (EVar "declKindsReadKnown") (EVar "gctx")) (EFieldAccess (EVar "m") "demDecls")))))) (EFieldAccess (EVar "m") "demKindEntries") (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls"))))
(DTypeSig false "refersAhead" (TyFun (TyApp (TyCon "List") (TyCon "IfaceFacts")) (TyCon "Bool")))
(DFunDef false "refersAhead" ((PVar "facts")) (ELetGroup ((lgb "places" (clause () (EApp (EVar "niFromPairs") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "f")) (ELet false PWild (EAnnot (EVar "f") (TyCon "IfaceFacts")) (ETuple (EFieldAccess (EVar "f") "name") (EVar "i"))))) (EVar "facts"))))) (lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "i") (PCons (PRec "IfaceFacts" ((rf "methods" None) (rf "supers" None)) true) (PVar "rest"))) (EBlock (DoLet false true (PVar "ahead") (ELam ((PVar "h")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "i")))) (EApp (EApp (EVar "niLookup") (EVar "h")) (EVar "places"))))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EVar "ahead") (EFieldAccess (EVar "s") "superHead")))) (EVar "supers")) (EApp (EApp (EVar "anyList") (ELam ((PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "ahead")) (EApp (EVar "constraintHeadsIn") (EVar "mty"))))) (EVar "methods"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "facts"))))
(DTypeSig false "classEnvRowsFix" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))))))
(DFunDef false "classEnvRowsFix" ((PVar "roundOf") (PVar "fuel") (PVar "rows")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ceRowHasConstructorParam")) (EVar "rows")))) (EVar "rows") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EVar "roundOf") (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "sameCeRowKinds") (EVar "rows")) (EVar "next")) (EVar "next") (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ceRowHasConstructorParam" (TyFun (TyCon "CeRow") (TyCon "Bool")))
(DFunDef false "ceRowHasConstructorParam" ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "slots")) (EApp (EVar "kindHasArrow") (EApp (EVar "kindOfParams") (EVar "slots"))))) (EApp (EVar "ceRowParamKinds") (EVar "r"))))
(DTypeSig false "sameCeRowKinds" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyCon "Bool"))))
(DFunDef false "sameCeRowKinds" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "kindsEq") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zipL") (EApp (EVar "ceRowParamKinds") (EVar "a"))) (EApp (EVar "ceRowParamKinds") (EVar "b")))) (EApp (EApp (EVar "sameCeRowKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameCeRowKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameCeRowKinds" (PWild PWild) (EVar "False"))
(DTypeSig true "ceParamKindsAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceParamKindsAt" ((PVar "cur") (PVar "ce") (PVar "o") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EApp (EVar "map") (EVar "kindOfParams")) (EApp (EVar "ceRowParamKinds") (EVar "row"))))) (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")))) (EVar "cur")) (EVar "ce"))))
(DData Public "IfaceFacts" () ((variant "IfaceFacts" (ConNamed (field "name" (TyCon "String")) (field "typarams" (TyApp (TyCon "List") (TyCon "String"))) (field "kinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "methods" (TyApp (TyCon "List") (TyCon "IfaceMethod"))) (field "supers" (TyApp (TyCon "List") (TyCon "Super"))) (field "origin" (TyCon "TyConOrigin")) (field "nameLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "classEnvDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "IfaceFacts"))))
(DFunDef false "classEnvDeclFacts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "classEnvDeclFact")) (EVar "prog")))
(DTypeSig false "classEnvDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "IfaceFacts"))))
(DFunDef false "classEnvDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "classEnvDeclFact") (EVar "d")))
(DFunDef false "classEnvDeclFact" ((PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" None) (rf "ifaceNameLoc" None)) true)) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IfaceFacts") (EVar "name")) (EVar "typarams")) (EVar "typaramKinds")) (EVar "methods")) (EVar "supers")) (EVar "ifaceOrigin")) (EVar "ifaceNameLoc"))))
(DFunDef false "classEnvDeclFact" (PWild) (EListLit))
(DTypeSig false "classEnvRowsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "ClassEnv") (TyCon "KindReads")) (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "IfaceFacts")) (TyApp (TyCon "List") (TyCon "CeRow"))))))))
(DFunDef false "classEnvRowsOf" ((PVar "gctx") (PVar "readsIn") (PVar "ord") (PVar "ce0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "ce") (PCons (PCon "IfaceFacts" (PVar "name") (PVar "typarams") (PVar "kinds") (PVar "methods") (PVar "supers") (PVar "o") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "readsIn") (EVar "ce"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "kinds"))) (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CeRow") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "name")))) (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "o"))))) (EVar "typarams")) (EApp (EApp (EVar "map") (EApp (EVar "ceMethodOf") (EVar "scope"))) (EVar "methods"))) (EVar "supers")) (EApp (EApp (EVar "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ifaceParamKindsDecl") (EVar "gctx")) (EVar "reads")) (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "fst") (EVar "pa"))) (EVar "supers")) (EVar "methods")))) (EApp (EApp (EVar "zipL") (EVar "typarams")) (EApp (EApp (EVar "padAnns") (EVar "typarams")) (EVar "kinds"))))) (EApp (EVar "requiredMethodNames") (EVar "methods"))) (EVar "loc"))) (DoExpr (EBinOp "::" (EVar "row") (EApp (EApp (EVar "go") (EApp (EApp (EVar "ceInsertRow") (EVar "row")) (EVar "ce"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "ce0")) (EVar "xs0"))))
(DTypeSig false "ceMethodOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "IfaceMethod") (TyCon "CeMethod"))))
(DFunDef false "ceMethodOf" ((PVar "scope") (PCon "IfaceMethod" (PVar "n") (PVar "ty") PWild PWild)) (ERecordCreate "CeMethod" ((fa "cmName" (EVar "n")) (fa "cmType" (EVar "ty")) (fa "cmScope" (EVar "scope")))))
(DTypeSig false "ceAddRows" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceAddRows" ((PVar "rows") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "r")) (EApp (EApp (EVar "ceInsertRow") (EVar "r")) (EVar "acc")))) (EVar "env")) (EVar "rows")))
(DTypeSig false "ceInsertRow" (TyFun (TyCon "CeRow") (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceInsertRow" ((PVar "r") (PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EBinOp "::" (EVar "r") (EFieldAccess (EVar "env") "ceRows"))) (fa "ceByKey" (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "ceRowKey") (EVar "r"))) (EVar "r")) (EFieldAccess (EVar "env") "ceByKey"))))))
(DTypeSig true "ceLookupAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow"))))))
(DFunDef false "ceLookupAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey"))) (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))) (EApp (EVar "Some") (EVar "r")) (EVar "None")))))
(DTypeSig false "ceLookupGraph" (TyFun (TyCon "RegKey") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceLookupGraph" ((PVar "key") (PVar "env")) (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey")))
(DTypeSig true "ceRowsVisibleAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsVisibleAt" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsOwnedBy" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "cur")))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceSlotKindsAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceSlotKindsAt" ((PVar "key") (PVar "cur") (PVar "i") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))) (ELam ((PVar "r")) (EApp (EApp (EVar "nthKindList") (EVar "i")) (EApp (EVar "ceRowParamKinds") (EVar "r"))))))
(DTypeSig true "ceRequiredAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ceRequiredAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "map") (EVar "ceRowRequired")) (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))))
(DTypeSig false "nthKindList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "nthKindList" (PWild (PList)) (EVar "None"))
(DFunDef false "nthKindList" ((PVar "i") (PCons (PVar "k") (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "nthKindList") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ceRowMethodNames" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowMethodNames" ((PVar "r")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "cmName"))) (EApp (EVar "ceRowMethods") (EVar "r"))))
(DTypeSig false "requiredMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requiredMethodNames" ((PList)) (EListLit))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild (PCon "None") PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "requiredMethodNames") (EVar "rest"))))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" PWild) PWild) (PVar "rest"))) (EApp (EVar "requiredMethodNames") (EVar "rest")))
(DTypeSig true "ceRowIfaceName" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowIfaceName" ((PVar "r")) (EMatch (EApp (EVar "ceRowIface") (EVar "r")) (arm (PRec "IfaceRef" ((rf "irName" (PVar "n"))) true) () (EVar "n"))))
(DTypeSig true "ceRowDoneKey" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowDoneKey" ((PVar "r")) (EApp (EVar "regKeyRender") (EApp (EVar "ceRowKey") (EVar "r"))))
(DTypeSig true "ceMethodTyAt" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "MethodTy")))))))
(DFunDef false "ceMethodTyAt" ((PVar "iface") (PVar "mname") (PVar "cur") (PVar "ce")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "ce"))) (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "ceMethodTyIn") (EApp (EVar "ceRowTyparams") (EVar "row"))) (EVar "mname")) (EApp (EVar "ceRowMethods") (EVar "row"))))))))
(DTypeSig false "ceMethodTyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CeMethod")) (TyApp (TyCon "Option") (TyCon "MethodTy"))))))
(DFunDef false "ceMethodTyIn" ((PVar "typarams") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "m") "cmName") (EVar "mname")) (EApp (EVar "Some") (ERecordCreate "MethodTy" ((fa "mtTyparams" (EVar "typarams")) (fa "mtType" (EFieldAccess (EVar "m") "cmType")) (fa "mtScope" (EFieldAccess (EVar "m") "cmScope"))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "padAnns" false) (mem "kindOfParams" false) (mem "KindReads" true) (mem "constraintHeadsIn" false) (mem "kindHasArrow" false) (mem "kindHeadOf" false) (mem "declKindEntriesIn" false) (mem "declKindsReadKnown" false) (mem "headKindsIn" false) (mem "kindsEq" false) (mem "declGradedScope" false) (mem "ifaceParamKindsDecl" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "CeRow" true) (mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "Kind" true) (mem "CeMethod" true) (mem "MethodTy" true))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "declEnvVisibleAt" false) (mem "tabNameIndexOnto" false) (mem "kindPublicDataDecl" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Loc" true) (mem "Super" true) (mem "TabKey" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false) (mem "niLookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "listLen" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regInsertK" false) (mem "RegKey" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "regLookupK" false))))
(DTypeSig true "superLookup" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Super")))))))
(DFunDef false "superLookup" ((PVar "gctx") (PVar "ir")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ceRowTyparams") (EVar "row")) (EApp (EVar "ceRowSupers") (EVar "row"))))) (EApp (EApp (EVar "ceLookupGraph") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces"))))))
(DTypeSig true "ceRowOfIface" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceRowOfIface" ((PVar "ce") (PVar "iface")) (EApp (EApp (EVar "ceLookupGraph") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EVar "ce")))
(DTypeSig false "ceRowKey" (TyFun (TyCon "CeRow") (TyCon "RegKey")))
(DFunDef false "ceRowKey" ((PCon "CeRow" (PVar "k") PWild PWild PWild PWild PWild PWild PWild PWild)) (EVar "k"))
(DTypeSig true "ceRowOrd" (TyFun (TyCon "CeRow") (TyCon "Int")))
(DFunDef false "ceRowOrd" ((PCon "CeRow" PWild (PVar "o") PWild PWild PWild PWild PWild PWild PWild)) (EVar "o"))
(DTypeSig true "ceRowIface" (TyFun (TyCon "CeRow") (TyCon "IfaceRef")))
(DFunDef false "ceRowIface" ((PCon "CeRow" PWild PWild (PVar "ir") PWild PWild PWild PWild PWild PWild)) (EVar "ir"))
(DTypeSig true "ceRowTyparams" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowTyparams" ((PCon "CeRow" PWild PWild PWild (PVar "tp") PWild PWild PWild PWild PWild)) (EVar "tp"))
(DTypeSig true "ceRowMethods" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "CeMethod"))))
(DFunDef false "ceRowMethods" ((PCon "CeRow" PWild PWild PWild PWild (PVar "ms") PWild PWild PWild PWild)) (EVar "ms"))
(DTypeSig true "ceRowSupers" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "Super"))))
(DFunDef false "ceRowSupers" ((PCon "CeRow" PWild PWild PWild PWild PWild (PVar "sups") PWild PWild PWild)) (EVar "sups"))
(DTypeSig true "ceRowParamKinds" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ceRowParamKinds" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild (PVar "pk") PWild PWild)) (EVar "pk"))
(DTypeSig true "ceRowRequired" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowRequired" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild (PVar "req") PWild)) (EVar "req"))
(DTypeSig true "ceRowLoc" (TyFun (TyCon "CeRow") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "ceRowLoc" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "classEnvFinish" (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))
(DFunDef false "classEnvFinish" ((PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ceRows"))))))
(DTypeSig true "buildClassEnvGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))))))
(DFunDef false "buildClassEnvGo" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "rows") (EMatch (EApp (EVar "classEnvDeclFacts") (EFieldAccess (EVar "m") "demDecls")) (arm (PList) () (EListLit)) (arm (PVar "facts") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "classEnvModuleRows") (EVar "gctx")) (EVar "known")) (EVar "knownIndex")) (EVar "m")) (EVar "env")) (EVar "facts"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "classEnvModuleRows" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "IfaceFacts")) (TyApp (TyCon "List") (TyCon "CeRow")))))))))
(DFunDef false "classEnvModuleRows" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "m") (PVar "env") (PVar "facts")) (EBlock (DoLet false false (PVar "heads") (EApp (EVar "headKindsIn") (EApp (EApp (EVar "tabNameIndexOnto") (EApp (EApp (EApp (EVar "ownKindEntries") (EVar "gctx")) (EVar "known")) (EVar "m"))) (EVar "knownIndex")))) (DoLet false false (PVar "readsIn") (ELam ((PVar "ce")) (ERecordCreate "KindReads" ((fa "krSlots" (EVar "heads")) (fa "krHeads" (EVar "heads")) (fa "krIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EFieldAccess (EVar "m") "demOrd")) (EVar "ce"))))))) (DoLet false false (PVar "roundOf") (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "classEnvRowsOf") (EVar "gctx")) (EVar "readsIn")) (EFieldAccess (EVar "m") "demOrd")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env"))) (EVar "facts")))) (DoLet false false (PVar "first") (EApp (EVar "roundOf") (EListLit))) (DoExpr (EIf (EApp (EVar "refersAhead") (EVar "facts")) (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EApp (EVar "listLen") (EVar "facts"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "ownKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ownKindEntries" ((PVar "gctx") (PVar "known") (PVar "m")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EVar "True")) (EVar "d"))) (EApp (EVar "kindPublicDataDecl") (EVar "d"))))) (EFieldAccess (EVar "m") "demDecls")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "known")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known"))) (EApp (EVar "not") (EApp (EApp (EVar "declKindsReadKnown") (EVar "gctx")) (EFieldAccess (EVar "m") "demDecls")))))) (EFieldAccess (EVar "m") "demKindEntries") (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls"))))
(DTypeSig false "refersAhead" (TyFun (TyApp (TyCon "List") (TyCon "IfaceFacts")) (TyCon "Bool")))
(DFunDef false "refersAhead" ((PVar "facts")) (ELetGroup ((lgb "places" (clause () (EApp (EVar "niFromPairs") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "f")) (ELet false PWild (EAnnot (EVar "f") (TyCon "IfaceFacts")) (ETuple (EFieldAccess (EVar "f") "name") (EVar "i"))))) (EVar "facts"))))) (lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "i") (PCons (PRec "IfaceFacts" ((rf "methods" None) (rf "supers" None)) true) (PVar "rest"))) (EBlock (DoLet false true (PVar "ahead") (ELam ((PVar "h")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "i")))) (EApp (EApp (EVar "niLookup") (EVar "h")) (EVar "places"))))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EVar "ahead") (EFieldAccess (EVar "s") "superHead")))) (EVar "supers")) (EApp (EApp (EVar "anyList") (ELam ((PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "ahead")) (EApp (EVar "constraintHeadsIn") (EVar "mty"))))) (EVar "methods"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "facts"))))
(DTypeSig false "classEnvRowsFix" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))))))
(DFunDef false "classEnvRowsFix" ((PVar "roundOf") (PVar "fuel") (PVar "rows")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ceRowHasConstructorParam")) (EVar "rows")))) (EVar "rows") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EVar "roundOf") (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "sameCeRowKinds") (EVar "rows")) (EVar "next")) (EVar "next") (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ceRowHasConstructorParam" (TyFun (TyCon "CeRow") (TyCon "Bool")))
(DFunDef false "ceRowHasConstructorParam" ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "slots")) (EApp (EVar "kindHasArrow") (EApp (EVar "kindOfParams") (EVar "slots"))))) (EApp (EVar "ceRowParamKinds") (EVar "r"))))
(DTypeSig false "sameCeRowKinds" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyCon "Bool"))))
(DFunDef false "sameCeRowKinds" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "kindsEq") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zipL") (EApp (EVar "ceRowParamKinds") (EVar "a"))) (EApp (EVar "ceRowParamKinds") (EVar "b")))) (EApp (EApp (EVar "sameCeRowKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameCeRowKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameCeRowKinds" (PWild PWild) (EVar "False"))
(DTypeSig true "ceParamKindsAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceParamKindsAt" ((PVar "cur") (PVar "ce") (PVar "o") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EApp (EMethodRef "map") (EVar "kindOfParams")) (EApp (EVar "ceRowParamKinds") (EVar "row"))))) (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")))) (EVar "cur")) (EVar "ce"))))
(DData Public "IfaceFacts" () ((variant "IfaceFacts" (ConNamed (field "name" (TyCon "String")) (field "typarams" (TyApp (TyCon "List") (TyCon "String"))) (field "kinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "methods" (TyApp (TyCon "List") (TyCon "IfaceMethod"))) (field "supers" (TyApp (TyCon "List") (TyCon "Super"))) (field "origin" (TyCon "TyConOrigin")) (field "nameLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "classEnvDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "IfaceFacts"))))
(DFunDef false "classEnvDeclFacts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "classEnvDeclFact")) (EVar "prog")))
(DTypeSig false "classEnvDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "IfaceFacts"))))
(DFunDef false "classEnvDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "classEnvDeclFact") (EVar "d")))
(DFunDef false "classEnvDeclFact" ((PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" None) (rf "ifaceNameLoc" None)) true)) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IfaceFacts") (EVar "name")) (EVar "typarams")) (EVar "typaramKinds")) (EVar "methods")) (EVar "supers")) (EVar "ifaceOrigin")) (EVar "ifaceNameLoc"))))
(DFunDef false "classEnvDeclFact" (PWild) (EListLit))
(DTypeSig false "classEnvRowsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "ClassEnv") (TyCon "KindReads")) (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "IfaceFacts")) (TyApp (TyCon "List") (TyCon "CeRow"))))))))
(DFunDef false "classEnvRowsOf" ((PVar "gctx") (PVar "readsIn") (PVar "ord") (PVar "ce0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "ce") (PCons (PCon "IfaceFacts" (PVar "name") (PVar "typarams") (PVar "kinds") (PVar "methods") (PVar "supers") (PVar "o") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "readsIn") (EVar "ce"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "kinds"))) (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CeRow") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "name")))) (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "o"))))) (EVar "typarams")) (EApp (EApp (EMethodRef "map") (EApp (EVar "ceMethodOf") (EVar "scope"))) (EVar "methods"))) (EVar "supers")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ifaceParamKindsDecl") (EVar "gctx")) (EVar "reads")) (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "fst") (EVar "pa"))) (EVar "supers")) (EVar "methods")))) (EApp (EApp (EVar "zipL") (EVar "typarams")) (EApp (EApp (EVar "padAnns") (EVar "typarams")) (EVar "kinds"))))) (EApp (EVar "requiredMethodNames") (EVar "methods"))) (EVar "loc"))) (DoExpr (EBinOp "::" (EVar "row") (EApp (EApp (EVar "go") (EApp (EApp (EVar "ceInsertRow") (EVar "row")) (EVar "ce"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "ce0")) (EVar "xs0"))))
(DTypeSig false "ceMethodOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "IfaceMethod") (TyCon "CeMethod"))))
(DFunDef false "ceMethodOf" ((PVar "scope") (PCon "IfaceMethod" (PVar "n") (PVar "ty") PWild PWild)) (ERecordCreate "CeMethod" ((fa "cmName" (EVar "n")) (fa "cmType" (EVar "ty")) (fa "cmScope" (EVar "scope")))))
(DTypeSig false "ceAddRows" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceAddRows" ((PVar "rows") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "r")) (EApp (EApp (EVar "ceInsertRow") (EVar "r")) (EVar "acc")))) (EVar "env")) (EVar "rows")))
(DTypeSig false "ceInsertRow" (TyFun (TyCon "CeRow") (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceInsertRow" ((PVar "r") (PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EBinOp "::" (EVar "r") (EFieldAccess (EVar "env") "ceRows"))) (fa "ceByKey" (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "ceRowKey") (EVar "r"))) (EVar "r")) (EFieldAccess (EVar "env") "ceByKey"))))))
(DTypeSig true "ceLookupAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow"))))))
(DFunDef false "ceLookupAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey"))) (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))) (EApp (EVar "Some") (EVar "r")) (EVar "None")))))
(DTypeSig false "ceLookupGraph" (TyFun (TyCon "RegKey") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceLookupGraph" ((PVar "key") (PVar "env")) (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey")))
(DTypeSig true "ceRowsVisibleAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsVisibleAt" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsOwnedBy" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "cur")))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceSlotKindsAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceSlotKindsAt" ((PVar "key") (PVar "cur") (PVar "i") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))) (ELam ((PVar "r")) (EApp (EApp (EVar "nthKindList") (EVar "i")) (EApp (EVar "ceRowParamKinds") (EVar "r"))))))
(DTypeSig true "ceRequiredAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ceRequiredAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EMethodRef "map") (EVar "ceRowRequired")) (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))))
(DTypeSig false "nthKindList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "nthKindList" (PWild (PList)) (EVar "None"))
(DFunDef false "nthKindList" ((PVar "i") (PCons (PVar "k") (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "nthKindList") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ceRowMethodNames" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowMethodNames" ((PVar "r")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "cmName"))) (EApp (EVar "ceRowMethods") (EVar "r"))))
(DTypeSig false "requiredMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requiredMethodNames" ((PList)) (EListLit))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild (PCon "None") PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "requiredMethodNames") (EVar "rest"))))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" PWild) PWild) (PVar "rest"))) (EApp (EVar "requiredMethodNames") (EVar "rest")))
(DTypeSig true "ceRowIfaceName" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowIfaceName" ((PVar "r")) (EMatch (EApp (EVar "ceRowIface") (EVar "r")) (arm (PRec "IfaceRef" ((rf "irName" (PVar "n"))) true) () (EVar "n"))))
(DTypeSig true "ceRowDoneKey" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowDoneKey" ((PVar "r")) (EApp (EVar "regKeyRender") (EApp (EVar "ceRowKey") (EVar "r"))))
(DTypeSig true "ceMethodTyAt" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "MethodTy")))))))
(DFunDef false "ceMethodTyAt" ((PVar "iface") (PVar "mname") (PVar "cur") (PVar "ce")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "ce"))) (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "ceMethodTyIn") (EApp (EVar "ceRowTyparams") (EVar "row"))) (EVar "mname")) (EApp (EVar "ceRowMethods") (EVar "row"))))))))
(DTypeSig false "ceMethodTyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CeMethod")) (TyApp (TyCon "Option") (TyCon "MethodTy"))))))
(DFunDef false "ceMethodTyIn" ((PVar "typarams") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "m") "cmName") (EVar "mname")) (EApp (EVar "Some") (ERecordCreate "MethodTy" ((fa "mtTyparams" (EVar "typarams")) (fa "mtType" (EFieldAccess (EVar "m") "cmType")) (fa "mtScope" (EFieldAccess (EVar "m") "cmScope"))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
