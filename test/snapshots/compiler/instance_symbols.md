# META
source_lines=184
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/instance_symbols.mdk - the symbol tag of each impl entry, unique among
-- the instances of its interface.

import frontend.ast.{Decl(..), ifaceIdentity}
import types.route_key.{implRouteKeyWord}
import ir.core_ir.{CImplEntry(..), CImplBody(..), ImplSym(..), CProgram(..)}
import types.dispatch_keys.{headTyconHead}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromNames
}
import types.private_mangle.{injectiveIdent}
import support.util.{noneHeadTag}

-- ── typeclass impls / interface defaults (slice 5) ─────────────────────────
-- Mirror eval.mdk's `declImplEntries` exactly: build the iface dispatch-position
-- table once, then emit one CImplEntry per impl-method clause (tagged by the
-- impl's concrete type head) and per interface default (untagged fallback).  The
-- method BODY is lowered to CExpr; the tag / positions / score are pure AST
-- computations shared with eval.mdk through types/dispatch_keys.mdk so the Core IR
-- stays Ty-free.  Lowering installs nothing: the Core-IR interpreter's reqCount
-- tables are installed by its drivers (`cevalMainOf`, `cevalOutputOf`), which
-- `cevalProgram` cannot do itself because it is handed a CProgram with no decls.

-- ── the declared impls, read off the impl DECLS ────────────────────────────────
-- a declared impl: its interface's identity and name, its head tag and its
-- canonical key
public export data ImplHead = ImplHead {
  headIfaceId : String,
  headIface : String,
  headTag : String,
  headKey : String,
}

-- One row per DECLARED impl.
-- `lowerDeclImpl` projects a `DImpl` to one `CImplEntry` per method it defines, so an
-- impl that inherits every method has no entry of its own; this table still lists it.
-- The head tag and key are computed exactly as `lowerImplMethod` computes an entry's
-- (`optionOr noneHeadTag (headTyconHead tys)`, `implRouteKeyWord implOrigin iface tys
-- None`), matched arm-for-arm with `lowerDeclImpl`, `DAttrib` unwrapping included
-- (#1037).  Its reader is `llvm_emit.preludeImplSymbols`, which needs the prelude's
-- own instances by key.
export
ifaceImplHeadTable : List Decl -> List ImplHead
ifaceImplHeadTable prog = flatMap ifaceImplHeadEntries prog

ifaceImplHeadEntries : Decl -> List ImplHead
-- #1037: matched arm-for-arm with `lowerDeclImpl`, which now unwraps `DAttrib` too.
ifaceImplHeadEntries (DAttrib _ d) = ifaceImplHeadEntries d
ifaceImplHeadEntries (DImpl { iface = ifaceName, implOrigin = o, tys = typeArgs, ... }) = [
  ImplHead {
    headIfaceId = ifaceIdentity o ifaceName,
    headIface = ifaceName,
    headTag = optionOr noneHeadTag (headTyconHead typeArgs),
    headKey = implRouteKeyWord o ifaceName typeArgs None,
  },
]
ifaceImplHeadEntries _ = []

-- ── emitted impl symbols: the one rule, and its collision guard (#1950) ───────
-- An impl method is emitted as `mdk_impl_<tag>_<method>`, where `<tag>` is the
-- encoded head tag when that head is the SOLE impl of (method, head), and otherwise
-- the encoded canonical dispatch key (the key that tells apart same-head impls whose
-- type arguments differ).  `stampImplSymbols` is
-- the only place that rule is written: it stamps every entry with its `ImplSym`, and
-- both emitters read the stamp.  The encoding is `private_mangle.injectiveIdent`,
-- which is injective, so two distinct keys can never reach one symbol through the
-- key arm.  The count of distinct keys at a (method, head) is over the entries of
-- the one lowered program, supplied and inherited alike, each key counted once (the
-- joint prelude+module list duplicates each prelude impl, and a multi-clause impl
-- contributes several entries sharing one key).
--
-- [pins] are (method, key, symTag) rows fixed by an earlier lowering whose object is
-- being linked against: the standalone prelude object (`llvm_emit_modules_main`'s
-- program half).  An entry named by a pin takes the pinned tag instead of the
-- whole-program answer, because a program impl that joins a prelude (method, head)
-- must not rename a symbol `prelude.o` already exports.
export
stampImplSymbols : List (String, String, String) -> CProgram -> CProgram
stampImplSymbols pins program = stampImplSymbolsWith False pins program

-- `stampImplSymbols`, or with [byKey] every entry named by its canonical key:
-- a unit cannot count the keys the other units hold at a head, so it takes the
-- name that needs no count.
export
stampImplSymbolsWith : Bool ->
  List (String, String, String) ->
  CProgram ->
  CProgram
stampImplSymbolsWith byKey pins (CProgram groups ctorArs ctorTypes impls mctx facts) =
  let rows = map implEntryRow impls
  let collide =
    if byKey then
      omFromNames (map ((m, tag, _) => implHeadKey m tag) rows) omEmpty
    else
      collidingHeads rows omEmpty omEmpty
  let pinned = pinTable pins omEmpty
  CProgram
    groups
    ctorArs
    ctorTypes
    (map (stampEntry collide pinned) impls)
    mctx
    facts

-- (method, head tag, canonical key) of an entry of either kind
implEntryRow : CImplEntry -> (String, String, String)
implEntryRow (CImplEntry m _ _ (CImplTagged tag key _ _ _ _ _)) = (m, tag, key)
implEntryRow (CImplEntry m _ _ (CImplDefault _ tag key _ _ _ _)) = (m, tag, key)

pinTable : List (String, String, String) -> OrdMap String -> OrdMap String
pinTable rows table =
  fold (acc (m, key, tag) => omInsert (implHeadKey m key) tag acc) table rows

stampEntry : OrdMap Unit -> OrdMap String -> CImplEntry -> CImplEntry
stampEntry collide pinned (CImplEntry m s d (CImplTagged tag key iface _ pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplTagged
      tag
      key
      iface
      (ImplSym (implSymTagFor collide pinned m tag key) "" "")
      pos
      pats
      body)
stampEntry collide pinned (CImplEntry m s d (CImplDefault w tag key _ pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplDefault
      w
      tag
      key
      (ImplSym
        (implSymTagFor collide pinned m tag key)
        (injectiveIdent w)
        (injectiveIdent key))
      pos
      pats
      body)

implSymTagFor : OrdMap Unit ->
  OrdMap String ->
  String ->
  String ->
  String ->
  String
implSymTagFor collide pinned method tag key =
  match omLookup (implHeadKey method key) pinned
    Some pinnedTag => pinnedTag
    None => implSymTagOf collide method tag key

-- the SYMBOL tag of an entry that is not pinned: the encoded head tag when it is the
-- sole impl of (method, head), else the encoded canonical key.
implSymTagOf : OrdMap Unit -> String -> String -> String -> String
implSymTagOf collide method tag key =
  if omHasKey (implHeadKey method tag) collide then
    injectiveIdent key
  else
    injectiveIdent tag

-- The (method, head tag) pairs carrying >= 2 DISTINCT canonical keys, computed once
-- in O(n log n) through the weight-balanced tree.
collidingHeads : List (String, String, String) ->
  OrdMap String ->
  OrdMap Unit ->
  OrdMap Unit
collidingHeads [] _ acc = acc
collidingHeads ((m, tag, key) :: rest) firstKey acc =
  match omLookup (implHeadKey m tag) firstKey
    None => collidingHeads rest (omInsert (implHeadKey m tag) key firstKey) acc
    Some k0 =>
      if k0 == key then
        collidingHeads rest firstKey acc
      else
        collidingHeads rest firstKey (omInsert (implHeadKey m tag) () acc)

-- `\n` cannot occur in a method name, a head tag or a route word, so this is an
-- injective rendering of the pair and safe as a map key.
implHeadKey : String -> String -> String
implHeadKey m tag = "\{m}\n\{tag}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ifaceIdentity" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true) (mem "CProgram" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "headTyconHead" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "injectiveIdent" false))))
(DUse false (UseGroup ("support" "util") ((mem "noneHeadTag" false))))
(DData Public "ImplHead" () ((variant "ImplHead" (ConNamed (field "headIfaceId" (TyCon "String")) (field "headIface" (TyCon "String")) (field "headTag" (TyCon "String")) (field "headKey" (TyCon "String"))))) ())
(DTypeSig true "ifaceImplHeadTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImplHead"))))
(DFunDef false "ifaceImplHeadTable" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ifaceImplHeadEntries")) (EVar "prog")))
(DTypeSig false "ifaceImplHeadEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImplHead"))))
(DFunDef false "ifaceImplHeadEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceImplHeadEntries") (EVar "d")))
(DFunDef false "ifaceImplHeadEntries" ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (ERecordCreate "ImplHead" ((fa "headIfaceId" (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (fa "headIface" (EVar "ifaceName")) (fa "headTag" (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (fa "headKey" (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))))))
(DFunDef false "ifaceImplHeadEntries" (PWild) (EListLit))
(DTypeSig true "stampImplSymbols" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampImplSymbols" ((PVar "pins") (PVar "program")) (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EVar "False")) (EVar "pins")) (EVar "program")))
(DTypeSig true "stampImplSymbolsWith" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampImplSymbolsWith" ((PVar "byKey") (PVar "pins") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "implEntryRow")) (EVar "impls"))) (DoLet false false (PVar "collide") (EIf (EVar "byKey") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "tag") PWild)) (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag")))) (EVar "rows"))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rows")) (EVar "omEmpty")) (EVar "omEmpty")))) (DoLet false false (PVar "pinned") (EApp (EApp (EVar "pinTable") (EVar "pins")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "stampEntry") (EVar "collide")) (EVar "pinned"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "implEntryRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplTagged" (PVar "tag") (PVar "key") PWild PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplDefault" PWild (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DTypeSig false "pinTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "pinTable" ((PVar "rows") (PVar "table")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "m") (PVar "key") (PVar "tag"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "key"))) (EVar "tag")) (EVar "acc")))) (EVar "table")) (EVar "rows")))
(DTypeSig false "stampEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (EApp (EVar "injectiveIdent") (EVar "w"))) (EApp (EVar "injectiveIdent") (EVar "key")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "implSymTagFor" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "implSymTagFor" ((PVar "collide") (PVar "pinned") (PVar "method") (PVar "tag") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "key"))) (EVar "pinned")) (arm (PCon "Some" (PVar "pinnedTag")) () (EVar "pinnedTag")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "implSymTagOf") (EVar "collide")) (EVar "method")) (EVar "tag")) (EVar "key")))))
(DTypeSig false "implSymTagOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "implSymTagOf" ((PVar "collide") (PVar "method") (PVar "tag") (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "tag"))) (EVar "collide")) (EApp (EVar "injectiveIdent") (EVar "key")) (EApp (EVar "injectiveIdent") (EVar "tag"))))
(DTypeSig false "collidingHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "collidingHeads" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "collidingHeads" ((PCons (PTuple (PVar "m") (PVar "tag") (PVar "key")) (PVar "rest")) (PVar "firstKey") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "firstKey")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "key")) (EVar "firstKey"))) (EVar "acc"))) (arm (PCon "Some" (PVar "k0")) () (EIf (EBinOp "==" (EVar "k0") (EVar "key")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EVar "acc")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (ELit LUnit)) (EVar "acc")))))))
(DTypeSig false "implHeadKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implHeadKey" ((PVar "m") (PVar "tag")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ifaceIdentity" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true) (mem "CProgram" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "headTyconHead" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "injectiveIdent" false))))
(DUse false (UseGroup ("support" "util") ((mem "noneHeadTag" false))))
(DData Public "ImplHead" () ((variant "ImplHead" (ConNamed (field "headIfaceId" (TyCon "String")) (field "headIface" (TyCon "String")) (field "headTag" (TyCon "String")) (field "headKey" (TyCon "String"))))) ())
(DTypeSig true "ifaceImplHeadTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImplHead"))))
(DFunDef false "ifaceImplHeadTable" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceImplHeadEntries")) (EVar "prog")))
(DTypeSig false "ifaceImplHeadEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImplHead"))))
(DFunDef false "ifaceImplHeadEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceImplHeadEntries") (EVar "d")))
(DFunDef false "ifaceImplHeadEntries" ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (ERecordCreate "ImplHead" ((fa "headIfaceId" (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (fa "headIface" (EVar "ifaceName")) (fa "headTag" (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (fa "headKey" (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))))))
(DFunDef false "ifaceImplHeadEntries" (PWild) (EListLit))
(DTypeSig true "stampImplSymbols" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampImplSymbols" ((PVar "pins") (PVar "program")) (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EVar "False")) (EVar "pins")) (EVar "program")))
(DTypeSig true "stampImplSymbolsWith" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampImplSymbolsWith" ((PVar "byKey") (PVar "pins") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "implEntryRow")) (EVar "impls"))) (DoLet false false (PVar "collide") (EIf (EVar "byKey") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "tag") PWild)) (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag")))) (EVar "rows"))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rows")) (EVar "omEmpty")) (EVar "omEmpty")))) (DoLet false false (PVar "pinned") (EApp (EApp (EVar "pinTable") (EVar "pins")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "stampEntry") (EVar "collide")) (EVar "pinned"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "implEntryRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplTagged" (PVar "tag") (PVar "key") PWild PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplDefault" PWild (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DTypeSig false "pinTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "pinTable" ((PVar "rows") (PVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "m") (PVar "key") (PVar "tag"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "key"))) (EVar "tag")) (EVar "acc")))) (EVar "table")) (EVar "rows")))
(DTypeSig false "stampEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (EApp (EVar "injectiveIdent") (EVar "w"))) (EApp (EVar "injectiveIdent") (EVar "key")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "implSymTagFor" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "implSymTagFor" ((PVar "collide") (PVar "pinned") (PVar "method") (PVar "tag") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "key"))) (EVar "pinned")) (arm (PCon "Some" (PVar "pinnedTag")) () (EVar "pinnedTag")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "implSymTagOf") (EVar "collide")) (EVar "method")) (EVar "tag")) (EVar "key")))))
(DTypeSig false "implSymTagOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "implSymTagOf" ((PVar "collide") (PVar "method") (PVar "tag") (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "tag"))) (EVar "collide")) (EApp (EVar "injectiveIdent") (EVar "key")) (EApp (EVar "injectiveIdent") (EVar "tag"))))
(DTypeSig false "collidingHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "collidingHeads" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "collidingHeads" ((PCons (PTuple (PVar "m") (PVar "tag") (PVar "key")) (PVar "rest")) (PVar "firstKey") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "firstKey")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "key")) (EVar "firstKey"))) (EVar "acc"))) (arm (PCon "Some" (PVar "k0")) () (EIf (EBinOp "==" (EVar "k0") (EVar "key")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EVar "acc")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (ELit LUnit)) (EVar "acc")))))))
(DTypeSig false "implHeadKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implHeadKey" ((PVar "m") (PVar "tag")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))))
