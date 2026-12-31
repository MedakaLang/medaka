# META
source_lines=387
stages=DESUGAR,MARK
# SOURCE
-- What a unit hands the units that see it, except what the emitter learned
-- (`backend.llvm_emit_unit_facts.UnitFacts`): its exact text codec and the renumbering of
-- the binder ids it carries, which are ordinals of the process that made them.
--
-- The text follows `ir.core_codec`'s token conventions under its own version,
-- with one string table for the whole text:
--
--   mdkunit1 <count> <len>:<bytes>...
--   <bindings> <instances> <unfoldings> <binds> <entries> <binders> 0

import hash_map.{HashMap, new, get, insertInPlace}
import list.{reverse}
import frontend.ast.{BinderId(..), noBinderId}
import ir.core_ir.{
  CBind,
  CImplEntry,
  LinkedBinding(..),
  LinkedMethod(..),
  LinkedInstance(..),
  Unfolding(..),
  UnfoldHead(..),
  UnfoldTarget(..),
  LinkedUnfolding(..),
}
import ir.core_locs.{mapBindBinderIds, mapEntryBinderIds}
import types.runtime_types.{BinderRow(..), RuntimeType(..)}
import ir.core_codec.{
  Writer,
  Reader,
  encodeStream,
  decodeStream,
  refuse,
  wInt,
  wStr,
  wBool,
  wList,
  wOpt,
  wLoc,
  wBinderId,
  wAddr,
  wLit,
  wRoute,
  wEvidence,
  wBind,
  wEntry,
  rInt,
  rStr,
  rBool,
  rList,
  rOpt,
  rLoc,
  rBinderId,
  rAddr,
  rLit,
  rRoute,
  rEvidence,
  rBind,
  rEntry,
}

-- What a unit hands the units that see it, except what the emitter learned.
public export data UnitRows = UnitRows {
  urBindings : List LinkedBinding,
  urInstances : List LinkedInstance,
  urUnfoldings : List LinkedUnfolding,
  urBinds : List CBind,  -- exposed function bodies
  urEntries : List CImplEntry,  -- exposed impl entries
  urBinders : List BinderRow,  -- one row per BinderId that urBinds/urEntries carry
}

-- ── entry points ────────────────────────────────────────────────────────────

-- The text of [rows]: everything in them, exactly.
export
encodeUnitRows : UnitRows -> String
encodeUnitRows rows = encodeStream "mdkunit1" (wRows rows)

-- The inverse.  `Err` names what was malformed and roughly where (token index).
export
decodeUnitRows : String -> Result String UnitRows
decodeUnitRows text = decodeStream "mdkunit1" rRows text

-- Every binder id that occurs in [binds] and [entries], each once, in the order
-- first met.  An id with a negative ordinal (`noBinderId`) is left out.
export
bodyBinderIds : List CBind -> List CImplEntry -> List BinderId
bodyBinderIds binds entries =
  let seen = new ()
  let found = Ref []
  let note bid = noteBinder seen found bid
  let _ = map (mapBindBinderIds note) binds
  let _ = map (mapEntryBinderIds note) entries
  reverse !found

noteBinder : HashMap String Unit -> Ref (List BinderId) -> BinderId -> BinderId
noteBinder seen found (bid@(BinderId mid n)) =
  if n >= 0 then
    let key = "\{intToString n} \{mid}"
    match get key seen
      Some _ => ()
      None =>
        insertInPlace key () seen
        found := bid :: !found
  bid

-- [rows] with [fresh] applied to every binder id whose ordinal is not negative,
-- in the bodies and in the binder table alike.  [fresh] must be a function of
-- its argument, so that the two stay in step.
export
renumberUnitRows : (BinderId -> BinderId) -> UnitRows -> UnitRows
renumberUnitRows fresh rows =
  let f bid = renumbered fresh bid
  { rows |
    urBinds = map (mapBindBinderIds f) rows.urBinds,
    urEntries = map (mapEntryBinderIds f) rows.urEntries,
    urBinders = map (mapRow f) rows.urBinders,
  }

-- [entry] with no binder id: a head that stands for an entry whose body is
-- elsewhere binds nothing a reader could ask after, and the ordinals a lowered
-- entry carries are those of the process that lowered it.
export
binderlessEntry : CImplEntry -> CImplEntry
binderlessEntry entry = mapEntryBinderIds (_ => noBinderId) entry

renumbered : (BinderId -> BinderId) -> BinderId -> BinderId
renumbered fresh (bid@(BinderId _ n)) = if n >= 0 then fresh bid else bid

-- ── the binder table ────────────────────────────────────────────────────────

mapRow : (BinderId -> BinderId) -> BinderRow -> BinderRow
mapRow f row = { row | brId = f row.brId }

-- ── writing ─────────────────────────────────────────────────────────────────

wRows : UnitRows -> Writer -> Unit
wRows (UnitRows bindings instances unfoldings binds entries binders) w =
  wList wBinding w bindings
  wList wInstance w instances
  wList wUnfoldingRow w unfoldings
  wList wBind w binds
  wList wEntry w entries
  wList wBinderRow w binders

wBinding : Writer -> LinkedBinding -> Unit
wBinding w (LinkedBinding name owner arity dicts) =
  wStr w name
  wStr w owner
  wInt w arity
  wInt w dicts

wMethod : Writer -> LinkedMethod -> Unit
wMethod w (LinkedMethod method arity) =
  wStr w method
  wInt w arity

wInstance : Writer -> LinkedInstance -> Unit
wInstance w (LinkedInstance key iface supers requires_ slots methods) =
  wStr w key
  wStr w iface
  wInt w supers
  wInt w requires_
  wInt w slots
  wList wMethod w methods

wUnfoldingRow : Writer -> LinkedUnfolding -> Unit
wUnfoldingRow w (LinkedUnfolding target unfolding) =
  wTarget w target
  wUnfolding w unfolding

wTarget : Writer -> UnfoldTarget -> Unit
wTarget w (TopLevel name) =
  wInt w 0
  wStr w name
wTarget w (ImplEntry method key) =
  wInt w 1
  wStr w method
  wStr w key

wUnfolding : Writer -> Unfolding -> Unit
wUnfolding w (Literal lit) =
  wInt w 0
  wLit w lit
wUnfolding w (NullaryCtor name) =
  wInt w 1
  wStr w name
wUnfolding w Identity = wInt w 2
wUnfolding w (Forward arity head site) =
  wInt w 3
  wInt w arity
  wHead w head
  wLoc w site
wUnfolding w (ForwardAtLeast slot bound arity head site) =
  wInt w 4
  wInt w slot
  wInt w bound
  wInt w arity
  wHead w head
  wLoc w site
wUnfolding w (ForwardWithLiteral lit arity head site) =
  wInt w 5
  wLit w lit
  wInt w arity
  wHead w head
  wLoc w site

wHead : Writer -> UnfoldHead -> Unit
wHead w (HeadVar name addr) =
  wInt w 0
  wStr w name
  wAddr w addr
wHead w (HeadMethod name ev) =
  wInt w 1
  wStr w name
  wEvidence w ev
wHead w (HeadDict name routes) =
  wInt w 2
  wStr w name
  wList wRoute w routes

wBinderRow : Writer -> BinderRow -> Unit
wBinderRow w (BinderRow bid name ty returns signed) =
  wBinderId w bid
  wStr w name
  wRuntimeType w ty
  wOpt wRuntimeType w returns
  wBool w signed

wRuntimeType : Writer -> RuntimeType -> Unit
wRuntimeType w RTInt = wInt w 0
wRuntimeType w RTFloat = wInt w 1
wRuntimeType w RTBool = wInt w 2
wRuntimeType w RTChar = wInt w 3
wRuntimeType w RTString = wInt w 4
wRuntimeType w RTUnit = wInt w 5
wRuntimeType w RTU64 = wInt w 6
wRuntimeType w RTI64 = wInt w 7
wRuntimeType w RTU32 = wInt w 8
wRuntimeType w RTI32 = wInt w 9
wRuntimeType w RTU16 = wInt w 10
wRuntimeType w RTU8 = wInt w 11
wRuntimeType w RTCon = wInt w 12
wRuntimeType w RTValue = wInt w 13

-- ── reading ─────────────────────────────────────────────────────────────────

rRows : Reader -> UnitRows
rRows r =
  let bindings = rList rBinding r
  let instances = rList rInstance r
  let unfoldings = rList rUnfoldingRow r
  let binds = rList rBind r
  let entries = rList rEntry r
  let binders = rList rBinderRow r
  UnitRows {
    urBindings = bindings,
    urInstances = instances,
    urUnfoldings = unfoldings,
    urBinds = binds,
    urEntries = entries,
    urBinders = binders,
  }

rBinding : Reader -> LinkedBinding
rBinding r =
  let name = rStr r
  let owner = rStr r
  let arity = rInt r
  let dicts = rInt r
  LinkedBinding {
    lbName = name,
    lbOwner = owner,
    lbArity = arity,
    lbDicts = dicts,
  }

rMethod : Reader -> LinkedMethod
rMethod r =
  let method = rStr r
  let arity = rInt r
  LinkedMethod { lmMethod = method, lmArity = arity }

rInstance : Reader -> LinkedInstance
rInstance r =
  let key = rStr r
  let iface = rStr r
  let supers = rInt r
  let requires_ = rInt r
  let slots = rInt r
  let methods = rList rMethod r
  LinkedInstance {
    liKey = key,
    liIface = iface,
    liSupers = supers,
    liRequires = requires_,
    liSlots = slots,
    liMethods = methods,
  }

rUnfoldingRow : Reader -> LinkedUnfolding
rUnfoldingRow r =
  let target = rTarget r
  let unfolding = rUnfolding r
  LinkedUnfolding { luTarget = target, luUnfolding = unfolding }

rTarget : Reader -> UnfoldTarget
rTarget r = match rInt r
  0 => TopLevel (rStr r)
  1 =>
    let method = rStr r
    let key = rStr r
    ImplEntry method key
  _ => refuse r "bad UnfoldTarget tag" (TopLevel "")

rUnfolding : Reader -> Unfolding
rUnfolding r = match rInt r
  0 => Literal (rLit r)
  1 => NullaryCtor (rStr r)
  2 => Identity
  3 =>
    let arity = rInt r
    let head = rHead r
    let site = rLoc r
    Forward arity head site
  4 =>
    let slot = rInt r
    let bound = rInt r
    let arity = rInt r
    let head = rHead r
    let site = rLoc r
    ForwardAtLeast slot bound arity head site
  5 =>
    let lit = rLit r
    let arity = rInt r
    let head = rHead r
    let site = rLoc r
    ForwardWithLiteral lit arity head site
  _ => refuse r "bad Unfolding tag" Identity

rHead : Reader -> UnfoldHead
rHead r = match rInt r
  0 =>
    let name = rStr r
    let addr = rAddr r
    HeadVar name addr
  1 =>
    let name = rStr r
    let ev = rEvidence r
    HeadMethod name ev
  2 =>
    let name = rStr r
    let routes = rList rRoute r
    HeadDict name routes
  _ => refuse r "bad UnfoldHead tag" (HeadDict "" [])

rBinderRow : Reader -> BinderRow
rBinderRow r =
  let bid = rBinderId r
  let name = rStr r
  let ty = rRuntimeType r
  let returns = rOpt rRuntimeType r
  let signed = rBool r
  BinderRow {
    brId = bid,
    brName = name,
    brType = ty,
    brReturns = returns,
    brSigned = signed,
  }

rRuntimeType : Reader -> RuntimeType
rRuntimeType r = match rInt r
  0 => RTInt
  1 => RTFloat
  2 => RTBool
  3 => RTChar
  4 => RTString
  5 => RTUnit
  6 => RTU64
  7 => RTI64
  8 => RTU32
  9 => RTI32
  10 => RTU16
  11 => RTU8
  12 => RTCon
  13 => RTValue
  _ => refuse r "bad RuntimeType tag" RTValue
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "noBinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" false) (mem "CImplEntry" false) (mem "LinkedBinding" true) (mem "LinkedMethod" true) (mem "LinkedInstance" true) (mem "Unfolding" true) (mem "UnfoldHead" true) (mem "UnfoldTarget" true) (mem "LinkedUnfolding" true))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindBinderIds" false) (mem "mapEntryBinderIds" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Writer" false) (mem "Reader" false) (mem "encodeStream" false) (mem "decodeStream" false) (mem "refuse" false) (mem "wInt" false) (mem "wStr" false) (mem "wBool" false) (mem "wList" false) (mem "wOpt" false) (mem "wLoc" false) (mem "wBinderId" false) (mem "wAddr" false) (mem "wLit" false) (mem "wRoute" false) (mem "wEvidence" false) (mem "wBind" false) (mem "wEntry" false) (mem "rInt" false) (mem "rStr" false) (mem "rBool" false) (mem "rList" false) (mem "rOpt" false) (mem "rLoc" false) (mem "rBinderId" false) (mem "rAddr" false) (mem "rLit" false) (mem "rRoute" false) (mem "rEvidence" false) (mem "rBind" false) (mem "rEntry" false))))
(DData Public "UnitRows" () ((variant "UnitRows" (ConNamed (field "urBindings" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "urInstances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "urUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "urBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "urEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "urBinders" (TyApp (TyCon "List") (TyCon "BinderRow")))))) ())
(DTypeSig true "encodeUnitRows" (TyFun (TyCon "UnitRows") (TyCon "String")))
(DFunDef false "encodeUnitRows" ((PVar "rows")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkunit1"))) (EApp (EVar "wRows") (EVar "rows"))))
(DTypeSig true "decodeUnitRows" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitRows"))))
(DFunDef false "decodeUnitRows" ((PVar "text")) (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkunit1"))) (EVar "rRows")) (EVar "text")))
(DTypeSig true "bodyBinderIds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "BinderId")))))
(DFunDef false "bodyBinderIds" ((PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "note") (ELam ((PVar "bid")) (EApp (EApp (EApp (EVar "noteBinder") (EVar "seen")) (EVar "found")) (EVar "bid")))) (DoLet false false PWild (EApp (EApp (EVar "map") (EApp (EVar "mapBindBinderIds") (EVar "note"))) (EVar "binds"))) (DoLet false false PWild (EApp (EApp (EVar "map") (EApp (EVar "mapEntryBinderIds") (EVar "note"))) (EVar "entries"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "found"))))))
(DTypeSig false "noteBinder" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "BinderId"))) (TyFun (TyCon "BinderId") (TyCon "BinderId")))))
(DFunDef false "noteBinder" ((PVar "seen") (PVar "found") (PAs "bid" (PCon "BinderId" (PVar "mid") (PVar "n")))) (EBlock (DoExpr (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "seen")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "bid") (EUnOp "!" (EVar "found")))))))))) (ELit LUnit))) (DoExpr (EVar "bid"))))
(DTypeSig true "renumberUnitRows" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "UnitRows") (TyCon "UnitRows"))))
(DFunDef false "renumberUnitRows" ((PVar "fresh") (PVar "rows")) (EBlock (DoLet false true (PVar "f") (ELam ((PVar "bid")) (EApp (EApp (EVar "renumbered") (EVar "fresh")) (EVar "bid")))) (DoExpr (ERecordUpdate (EVar "rows") ((fa "urBinds" (EApp (EApp (EVar "map") (EApp (EVar "mapBindBinderIds") (EVar "f"))) (EFieldAccess (EVar "rows") "urBinds"))) (fa "urEntries" (EApp (EApp (EVar "map") (EApp (EVar "mapEntryBinderIds") (EVar "f"))) (EFieldAccess (EVar "rows") "urEntries"))) (fa "urBinders" (EApp (EApp (EVar "map") (EApp (EVar "mapRow") (EVar "f"))) (EFieldAccess (EVar "rows") "urBinders"))))))))
(DTypeSig true "binderlessEntry" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "binderlessEntry" ((PVar "entry")) (EApp (EApp (EVar "mapEntryBinderIds") (ELam (PWild) (EVar "noBinderId"))) (EVar "entry")))
(DTypeSig false "renumbered" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "BinderId") (TyCon "BinderId"))))
(DFunDef false "renumbered" ((PVar "fresh") (PAs "bid" (PCon "BinderId" PWild (PVar "n")))) (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "fresh") (EVar "bid")) (EVar "bid")))
(DTypeSig false "mapRow" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "BinderRow") (TyCon "BinderRow"))))
(DFunDef false "mapRow" ((PVar "f") (PVar "row")) (ERecordUpdate (EVar "row") ((fa "brId" (EApp (EVar "f") (EFieldAccess (EVar "row") "brId"))))))
(DTypeSig false "wRows" (TyFun (TyCon "UnitRows") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "wRows" ((PCon "UnitRows" (PVar "bindings") (PVar "instances") (PVar "unfoldings") (PVar "binds") (PVar "entries") (PVar "binders")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBinding")) (EVar "w")) (EVar "bindings"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInstance")) (EVar "w")) (EVar "instances"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wUnfoldingRow")) (EVar "w")) (EVar "unfoldings"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBind")) (EVar "w")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEntry")) (EVar "w")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBinderRow")) (EVar "w")) (EVar "binders")))))
(DTypeSig false "wBinding" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedBinding") (TyCon "Unit"))))
(DFunDef false "wBinding" ((PVar "w") (PCon "LinkedBinding" (PVar "name") (PVar "owner") (PVar "arity") (PVar "dicts"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "owner"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "dicts")))))
(DTypeSig false "wMethod" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedMethod") (TyCon "Unit"))))
(DFunDef false "wMethod" ((PVar "w") (PCon "LinkedMethod" (PVar "method") (PVar "arity"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity")))))
(DTypeSig false "wInstance" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedInstance") (TyCon "Unit"))))
(DFunDef false "wInstance" ((PVar "w") (PCon "LinkedInstance" (PVar "key") (PVar "iface") (PVar "supers") (PVar "requires_") (PVar "slots") (PVar "methods"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "supers"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "requires_"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wMethod")) (EVar "w")) (EVar "methods")))))
(DTypeSig false "wUnfoldingRow" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedUnfolding") (TyCon "Unit"))))
(DFunDef false "wUnfoldingRow" ((PVar "w") (PCon "LinkedUnfolding" (PVar "target") (PVar "unfolding"))) (EBlock (DoExpr (EApp (EApp (EVar "wTarget") (EVar "w")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "wUnfolding") (EVar "w")) (EVar "unfolding")))))
(DTypeSig false "wTarget" (TyFun (TyCon "Writer") (TyFun (TyCon "UnfoldTarget") (TyCon "Unit"))))
(DFunDef false "wTarget" ((PVar "w") (PCon "TopLevel" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wTarget" ((PVar "w") (PCon "ImplEntry" (PVar "method") (PVar "key"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key")))))
(DTypeSig false "wUnfolding" (TyFun (TyCon "Writer") (TyFun (TyCon "Unfolding") (TyCon "Unit"))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "Literal" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "NullaryCtor" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "Identity")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "Forward" (PVar "arity") (PVar "head") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "ForwardAtLeast" (PVar "slot") (PVar "bound") (PVar "arity") (PVar "head") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "slot"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "ForwardWithLiteral" (PVar "lit") (PVar "arity") (PVar "head") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DTypeSig false "wHead" (TyFun (TyCon "Writer") (TyFun (TyCon "UnfoldHead") (TyCon "Unit"))))
(DFunDef false "wHead" ((PVar "w") (PCon "HeadVar" (PVar "name") (PVar "addr"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wAddr") (EVar "w")) (EVar "addr")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HeadMethod" (PVar "name") (PVar "ev"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wEvidence") (EVar "w")) (EVar "ev")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HeadDict" (PVar "name") (PVar "routes"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "routes")))))
(DTypeSig false "wBinderRow" (TyFun (TyCon "Writer") (TyFun (TyCon "BinderRow") (TyCon "Unit"))))
(DFunDef false "wBinderRow" ((PVar "w") (PCon "BinderRow" (PVar "bid") (PVar "name") (PVar "ty") (PVar "returns") (PVar "signed"))) (EBlock (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wRuntimeType") (EVar "w")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wRuntimeType")) (EVar "w")) (EVar "returns"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "signed")))))
(DTypeSig false "wRuntimeType" (TyFun (TyCon "Writer") (TyFun (TyCon "RuntimeType") (TyCon "Unit"))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTInt")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTFloat")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTBool")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTChar")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTString")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTI64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTI32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU16")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU8")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTCon")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 12))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTValue")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 13))))
(DTypeSig false "rRows" (TyFun (TyCon "Reader") (TyCon "UnitRows")))
(DFunDef false "rRows" ((PVar "r")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EVar "rList") (EVar "rBinding")) (EVar "r"))) (DoLet false false (PVar "instances") (EApp (EApp (EVar "rList") (EVar "rInstance")) (EVar "r"))) (DoLet false false (PVar "unfoldings") (EApp (EApp (EVar "rList") (EVar "rUnfoldingRow")) (EVar "r"))) (DoLet false false (PVar "binds") (EApp (EApp (EVar "rList") (EVar "rBind")) (EVar "r"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "rList") (EVar "rEntry")) (EVar "r"))) (DoLet false false (PVar "binders") (EApp (EApp (EVar "rList") (EVar "rBinderRow")) (EVar "r"))) (DoExpr (ERecordCreate "UnitRows" ((fa "urBindings" (EVar "bindings")) (fa "urInstances" (EVar "instances")) (fa "urUnfoldings" (EVar "unfoldings")) (fa "urBinds" (EVar "binds")) (fa "urEntries" (EVar "entries")) (fa "urBinders" (EVar "binders")))))))
(DTypeSig false "rBinding" (TyFun (TyCon "Reader") (TyCon "LinkedBinding")))
(DFunDef false "rBinding" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "owner") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "dicts") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (ERecordCreate "LinkedBinding" ((fa "lbName" (EVar "name")) (fa "lbOwner" (EVar "owner")) (fa "lbArity" (EVar "arity")) (fa "lbDicts" (EVar "dicts")))))))
(DTypeSig false "rMethod" (TyFun (TyCon "Reader") (TyCon "LinkedMethod")))
(DFunDef false "rMethod" ((PVar "r")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (ERecordCreate "LinkedMethod" ((fa "lmMethod" (EVar "method")) (fa "lmArity" (EVar "arity")))))))
(DTypeSig false "rInstance" (TyFun (TyCon "Reader") (TyCon "LinkedInstance")))
(DFunDef false "rInstance" ((PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "supers") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "requires_") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "slots") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "rList") (EVar "rMethod")) (EVar "r"))) (DoExpr (ERecordCreate "LinkedInstance" ((fa "liKey" (EVar "key")) (fa "liIface" (EVar "iface")) (fa "liSupers" (EVar "supers")) (fa "liRequires" (EVar "requires_")) (fa "liSlots" (EVar "slots")) (fa "liMethods" (EVar "methods")))))))
(DTypeSig false "rUnfoldingRow" (TyFun (TyCon "Reader") (TyCon "LinkedUnfolding")))
(DFunDef false "rUnfoldingRow" ((PVar "r")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "rTarget") (EVar "r"))) (DoLet false false (PVar "unfolding") (EApp (EVar "rUnfolding") (EVar "r"))) (DoExpr (ERecordCreate "LinkedUnfolding" ((fa "luTarget" (EVar "target")) (fa "luUnfolding" (EVar "unfolding")))))))
(DTypeSig false "rTarget" (TyFun (TyCon "Reader") (TyCon "UnfoldTarget")))
(DFunDef false "rTarget" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "TopLevel") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "method") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "ImplEntry") (EVar "method")) (EVar "key"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad UnfoldTarget tag"))) (EApp (EVar "TopLevel") (ELit (LString "")))))))
(DTypeSig false "rUnfolding" (TyFun (TyCon "Reader") (TyCon "Unfolding")))
(DFunDef false "rUnfolding" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "Literal") (EApp (EVar "rLit") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "NullaryCtor") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 2)) () (EVar "Identity")) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "Forward") (EVar "arity")) (EVar "head")) (EVar "site"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "bound") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "bound")) (EVar "arity")) (EVar "head")) (EVar "site"))))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "lit") (EApp (EVar "rLit") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "arity")) (EVar "head")) (EVar "site"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Unfolding tag"))) (EVar "Identity")))))
(DTypeSig false "rHead" (TyFun (TyCon "Reader") (TyCon "UnfoldHead")))
(DFunDef false "rHead" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "addr") (EApp (EVar "rAddr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "HeadVar") (EVar "name")) (EVar "addr"))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ev") (EApp (EVar "rEvidence") (EVar "r"))) (DoExpr (EApp (EApp (EVar "HeadMethod") (EVar "name")) (EVar "ev"))))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "routes") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "HeadDict") (EVar "name")) (EVar "routes"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad UnfoldHead tag"))) (EApp (EApp (EVar "HeadDict") (ELit (LString ""))) (EListLit))))))
(DTypeSig false "rBinderRow" (TyFun (TyCon "Reader") (TyCon "BinderRow")))
(DFunDef false "rBinderRow" ((PVar "r")) (EBlock (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ty") (EApp (EVar "rRuntimeType") (EVar "r"))) (DoLet false false (PVar "returns") (EApp (EApp (EVar "rOpt") (EVar "rRuntimeType")) (EVar "r"))) (DoLet false false (PVar "signed") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "name")) (fa "brType" (EVar "ty")) (fa "brReturns" (EVar "returns")) (fa "brSigned" (EVar "signed")))))))
(DTypeSig false "rRuntimeType" (TyFun (TyCon "Reader") (TyCon "RuntimeType")))
(DFunDef false "rRuntimeType" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "RTInt")) (arm (PLit (LInt 1)) () (EVar "RTFloat")) (arm (PLit (LInt 2)) () (EVar "RTBool")) (arm (PLit (LInt 3)) () (EVar "RTChar")) (arm (PLit (LInt 4)) () (EVar "RTString")) (arm (PLit (LInt 5)) () (EVar "RTUnit")) (arm (PLit (LInt 6)) () (EVar "RTU64")) (arm (PLit (LInt 7)) () (EVar "RTI64")) (arm (PLit (LInt 8)) () (EVar "RTU32")) (arm (PLit (LInt 9)) () (EVar "RTI32")) (arm (PLit (LInt 10)) () (EVar "RTU16")) (arm (PLit (LInt 11)) () (EVar "RTU8")) (arm (PLit (LInt 12)) () (EVar "RTCon")) (arm (PLit (LInt 13)) () (EVar "RTValue")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad RuntimeType tag"))) (EVar "RTValue")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "noBinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" false) (mem "CImplEntry" false) (mem "LinkedBinding" true) (mem "LinkedMethod" true) (mem "LinkedInstance" true) (mem "Unfolding" true) (mem "UnfoldHead" true) (mem "UnfoldTarget" true) (mem "LinkedUnfolding" true))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindBinderIds" false) (mem "mapEntryBinderIds" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Writer" false) (mem "Reader" false) (mem "encodeStream" false) (mem "decodeStream" false) (mem "refuse" false) (mem "wInt" false) (mem "wStr" false) (mem "wBool" false) (mem "wList" false) (mem "wOpt" false) (mem "wLoc" false) (mem "wBinderId" false) (mem "wAddr" false) (mem "wLit" false) (mem "wRoute" false) (mem "wEvidence" false) (mem "wBind" false) (mem "wEntry" false) (mem "rInt" false) (mem "rStr" false) (mem "rBool" false) (mem "rList" false) (mem "rOpt" false) (mem "rLoc" false) (mem "rBinderId" false) (mem "rAddr" false) (mem "rLit" false) (mem "rRoute" false) (mem "rEvidence" false) (mem "rBind" false) (mem "rEntry" false))))
(DData Public "UnitRows" () ((variant "UnitRows" (ConNamed (field "urBindings" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "urInstances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "urUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "urBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "urEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "urBinders" (TyApp (TyCon "List") (TyCon "BinderRow")))))) ())
(DTypeSig true "encodeUnitRows" (TyFun (TyCon "UnitRows") (TyCon "String")))
(DFunDef false "encodeUnitRows" ((PVar "rows")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkunit1"))) (EApp (EVar "wRows") (EVar "rows"))))
(DTypeSig true "decodeUnitRows" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitRows"))))
(DFunDef false "decodeUnitRows" ((PVar "text")) (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkunit1"))) (EVar "rRows")) (EVar "text")))
(DTypeSig true "bodyBinderIds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "BinderId")))))
(DFunDef false "bodyBinderIds" ((PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "note") (ELam ((PVar "bid")) (EApp (EApp (EApp (EVar "noteBinder") (EVar "seen")) (EVar "found")) (EVar "bid")))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBindBinderIds") (EVar "note"))) (EVar "binds"))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (EApp (EVar "mapEntryBinderIds") (EVar "note"))) (EVar "entries"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "found"))))))
(DTypeSig false "noteBinder" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "BinderId"))) (TyFun (TyCon "BinderId") (TyCon "BinderId")))))
(DFunDef false "noteBinder" ((PVar "seen") (PVar "found") (PAs "bid" (PCon "BinderId" (PVar "mid") (PVar "n")))) (EBlock (DoExpr (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "seen")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "bid") (EUnOp "!" (EVar "found")))))))))) (ELit LUnit))) (DoExpr (EVar "bid"))))
(DTypeSig true "renumberUnitRows" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "UnitRows") (TyCon "UnitRows"))))
(DFunDef false "renumberUnitRows" ((PVar "fresh") (PVar "rows")) (EBlock (DoLet false true (PVar "f") (ELam ((PVar "bid")) (EApp (EApp (EVar "renumbered") (EVar "fresh")) (EVar "bid")))) (DoExpr (ERecordUpdate (EVar "rows") ((fa "urBinds" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBindBinderIds") (EVar "f"))) (EFieldAccess (EVar "rows") "urBinds"))) (fa "urEntries" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapEntryBinderIds") (EVar "f"))) (EFieldAccess (EVar "rows") "urEntries"))) (fa "urBinders" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapRow") (EVar "f"))) (EFieldAccess (EVar "rows") "urBinders"))))))))
(DTypeSig true "binderlessEntry" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "binderlessEntry" ((PVar "entry")) (EApp (EApp (EVar "mapEntryBinderIds") (ELam (PWild) (EVar "noBinderId"))) (EVar "entry")))
(DTypeSig false "renumbered" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "BinderId") (TyCon "BinderId"))))
(DFunDef false "renumbered" ((PVar "fresh") (PAs "bid" (PCon "BinderId" PWild (PVar "n")))) (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "fresh") (EVar "bid")) (EVar "bid")))
(DTypeSig false "mapRow" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "BinderRow") (TyCon "BinderRow"))))
(DFunDef false "mapRow" ((PVar "f") (PVar "row")) (ERecordUpdate (EVar "row") ((fa "brId" (EApp (EVar "f") (EFieldAccess (EVar "row") "brId"))))))
(DTypeSig false "wRows" (TyFun (TyCon "UnitRows") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "wRows" ((PCon "UnitRows" (PVar "bindings") (PVar "instances") (PVar "unfoldings") (PVar "binds") (PVar "entries") (PVar "binders")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBinding")) (EVar "w")) (EVar "bindings"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInstance")) (EVar "w")) (EVar "instances"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wUnfoldingRow")) (EVar "w")) (EVar "unfoldings"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBind")) (EVar "w")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEntry")) (EVar "w")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBinderRow")) (EVar "w")) (EVar "binders")))))
(DTypeSig false "wBinding" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedBinding") (TyCon "Unit"))))
(DFunDef false "wBinding" ((PVar "w") (PCon "LinkedBinding" (PVar "name") (PVar "owner") (PVar "arity") (PVar "dicts"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "owner"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "dicts")))))
(DTypeSig false "wMethod" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedMethod") (TyCon "Unit"))))
(DFunDef false "wMethod" ((PVar "w") (PCon "LinkedMethod" (PVar "method") (PVar "arity"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity")))))
(DTypeSig false "wInstance" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedInstance") (TyCon "Unit"))))
(DFunDef false "wInstance" ((PVar "w") (PCon "LinkedInstance" (PVar "key") (PVar "iface") (PVar "supers") (PVar "requires_") (PVar "slots") (PVar "methods"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "supers"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "requires_"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wMethod")) (EVar "w")) (EVar "methods")))))
(DTypeSig false "wUnfoldingRow" (TyFun (TyCon "Writer") (TyFun (TyCon "LinkedUnfolding") (TyCon "Unit"))))
(DFunDef false "wUnfoldingRow" ((PVar "w") (PCon "LinkedUnfolding" (PVar "target") (PVar "unfolding"))) (EBlock (DoExpr (EApp (EApp (EVar "wTarget") (EVar "w")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "wUnfolding") (EVar "w")) (EVar "unfolding")))))
(DTypeSig false "wTarget" (TyFun (TyCon "Writer") (TyFun (TyCon "UnfoldTarget") (TyCon "Unit"))))
(DFunDef false "wTarget" ((PVar "w") (PCon "TopLevel" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wTarget" ((PVar "w") (PCon "ImplEntry" (PVar "method") (PVar "key"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key")))))
(DTypeSig false "wUnfolding" (TyFun (TyCon "Writer") (TyFun (TyCon "Unfolding") (TyCon "Unit"))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "Literal" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "NullaryCtor" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "Identity")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "Forward" (PVar "arity") (PVar "head") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "ForwardAtLeast" (PVar "slot") (PVar "bound") (PVar "arity") (PVar "head") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "slot"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wUnfolding" ((PVar "w") (PCon "ForwardWithLiteral" (PVar "lit") (PVar "arity") (PVar "head") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DTypeSig false "wHead" (TyFun (TyCon "Writer") (TyFun (TyCon "UnfoldHead") (TyCon "Unit"))))
(DFunDef false "wHead" ((PVar "w") (PCon "HeadVar" (PVar "name") (PVar "addr"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wAddr") (EVar "w")) (EVar "addr")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HeadMethod" (PVar "name") (PVar "ev"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wEvidence") (EVar "w")) (EVar "ev")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HeadDict" (PVar "name") (PVar "routes"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "routes")))))
(DTypeSig false "wBinderRow" (TyFun (TyCon "Writer") (TyFun (TyCon "BinderRow") (TyCon "Unit"))))
(DFunDef false "wBinderRow" ((PVar "w") (PCon "BinderRow" (PVar "bid") (PVar "name") (PVar "ty") (PVar "returns") (PVar "signed"))) (EBlock (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wRuntimeType") (EVar "w")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wRuntimeType")) (EVar "w")) (EVar "returns"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "signed")))))
(DTypeSig false "wRuntimeType" (TyFun (TyCon "Writer") (TyFun (TyCon "RuntimeType") (TyCon "Unit"))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTInt")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTFloat")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTBool")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTChar")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTString")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTI64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTI32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU16")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTU8")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTCon")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 12))))
(DFunDef false "wRuntimeType" ((PVar "w") (PCon "RTValue")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 13))))
(DTypeSig false "rRows" (TyFun (TyCon "Reader") (TyCon "UnitRows")))
(DFunDef false "rRows" ((PVar "r")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EVar "rList") (EVar "rBinding")) (EVar "r"))) (DoLet false false (PVar "instances") (EApp (EApp (EVar "rList") (EVar "rInstance")) (EVar "r"))) (DoLet false false (PVar "unfoldings") (EApp (EApp (EVar "rList") (EVar "rUnfoldingRow")) (EVar "r"))) (DoLet false false (PVar "binds") (EApp (EApp (EVar "rList") (EVar "rBind")) (EVar "r"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "rList") (EVar "rEntry")) (EVar "r"))) (DoLet false false (PVar "binders") (EApp (EApp (EVar "rList") (EVar "rBinderRow")) (EVar "r"))) (DoExpr (ERecordCreate "UnitRows" ((fa "urBindings" (EVar "bindings")) (fa "urInstances" (EVar "instances")) (fa "urUnfoldings" (EVar "unfoldings")) (fa "urBinds" (EVar "binds")) (fa "urEntries" (EVar "entries")) (fa "urBinders" (EVar "binders")))))))
(DTypeSig false "rBinding" (TyFun (TyCon "Reader") (TyCon "LinkedBinding")))
(DFunDef false "rBinding" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "owner") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "dicts") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (ERecordCreate "LinkedBinding" ((fa "lbName" (EVar "name")) (fa "lbOwner" (EVar "owner")) (fa "lbArity" (EVar "arity")) (fa "lbDicts" (EVar "dicts")))))))
(DTypeSig false "rMethod" (TyFun (TyCon "Reader") (TyCon "LinkedMethod")))
(DFunDef false "rMethod" ((PVar "r")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (ERecordCreate "LinkedMethod" ((fa "lmMethod" (EVar "method")) (fa "lmArity" (EVar "arity")))))))
(DTypeSig false "rInstance" (TyFun (TyCon "Reader") (TyCon "LinkedInstance")))
(DFunDef false "rInstance" ((PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "supers") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "requires_") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "slots") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "rList") (EVar "rMethod")) (EVar "r"))) (DoExpr (ERecordCreate "LinkedInstance" ((fa "liKey" (EVar "key")) (fa "liIface" (EVar "iface")) (fa "liSupers" (EVar "supers")) (fa "liRequires" (EVar "requires_")) (fa "liSlots" (EVar "slots")) (fa "liMethods" (EVar "methods")))))))
(DTypeSig false "rUnfoldingRow" (TyFun (TyCon "Reader") (TyCon "LinkedUnfolding")))
(DFunDef false "rUnfoldingRow" ((PVar "r")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "rTarget") (EVar "r"))) (DoLet false false (PVar "unfolding") (EApp (EVar "rUnfolding") (EVar "r"))) (DoExpr (ERecordCreate "LinkedUnfolding" ((fa "luTarget" (EVar "target")) (fa "luUnfolding" (EVar "unfolding")))))))
(DTypeSig false "rTarget" (TyFun (TyCon "Reader") (TyCon "UnfoldTarget")))
(DFunDef false "rTarget" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "TopLevel") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "method") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "ImplEntry") (EVar "method")) (EVar "key"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad UnfoldTarget tag"))) (EApp (EVar "TopLevel") (ELit (LString "")))))))
(DTypeSig false "rUnfolding" (TyFun (TyCon "Reader") (TyCon "Unfolding")))
(DFunDef false "rUnfolding" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "Literal") (EApp (EVar "rLit") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "NullaryCtor") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 2)) () (EVar "Identity")) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "Forward") (EVar "arity")) (EVar "head")) (EVar "site"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "bound") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "bound")) (EVar "arity")) (EVar "head")) (EVar "site"))))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "lit") (EApp (EVar "rLit") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "arity")) (EVar "head")) (EVar "site"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Unfolding tag"))) (EVar "Identity")))))
(DTypeSig false "rHead" (TyFun (TyCon "Reader") (TyCon "UnfoldHead")))
(DFunDef false "rHead" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "addr") (EApp (EVar "rAddr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "HeadVar") (EVar "name")) (EVar "addr"))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ev") (EApp (EVar "rEvidence") (EVar "r"))) (DoExpr (EApp (EApp (EVar "HeadMethod") (EVar "name")) (EVar "ev"))))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "routes") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "HeadDict") (EVar "name")) (EVar "routes"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad UnfoldHead tag"))) (EApp (EApp (EVar "HeadDict") (ELit (LString ""))) (EListLit))))))
(DTypeSig false "rBinderRow" (TyFun (TyCon "Reader") (TyCon "BinderRow")))
(DFunDef false "rBinderRow" ((PVar "r")) (EBlock (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ty") (EApp (EVar "rRuntimeType") (EVar "r"))) (DoLet false false (PVar "returns") (EApp (EApp (EVar "rOpt") (EVar "rRuntimeType")) (EVar "r"))) (DoLet false false (PVar "signed") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "name")) (fa "brType" (EVar "ty")) (fa "brReturns" (EVar "returns")) (fa "brSigned" (EVar "signed")))))))
(DTypeSig false "rRuntimeType" (TyFun (TyCon "Reader") (TyCon "RuntimeType")))
(DFunDef false "rRuntimeType" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "RTInt")) (arm (PLit (LInt 1)) () (EVar "RTFloat")) (arm (PLit (LInt 2)) () (EVar "RTBool")) (arm (PLit (LInt 3)) () (EVar "RTChar")) (arm (PLit (LInt 4)) () (EVar "RTString")) (arm (PLit (LInt 5)) () (EVar "RTUnit")) (arm (PLit (LInt 6)) () (EVar "RTU64")) (arm (PLit (LInt 7)) () (EVar "RTI64")) (arm (PLit (LInt 8)) () (EVar "RTU32")) (arm (PLit (LInt 9)) () (EVar "RTI32")) (arm (PLit (LInt 10)) () (EVar "RTU16")) (arm (PLit (LInt 11)) () (EVar "RTU8")) (arm (PLit (LInt 12)) () (EVar "RTCon")) (arm (PLit (LInt 13)) () (EVar "RTValue")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad RuntimeType tag"))) (EVar "RTValue")))))
