# META
source_lines=312
stages=DESUGAR,MARK
# SOURCE
-- Tail recursion modulo constructors: the defines that loop over a destination slot,
-- for one function and for a group that shares a loop.

import backend.llvm_emit_dest.{gDispFnArity, gDispLabel}
import backend.llvm_emit_expr.{emitClauseTree, emitTrmcBody, emitGDispBody}
import backend.llvm_emit_params.{implParamDecls, clauseParamName}
import backend.llvm_emit_shapes.{maxInt, clausePairs, allPVar}
import backend.llvm_emit_sigs.{sigLookup}
import backend.llvm_emit_sites.{siteFtBody}
import backend.llvm_emit_state.{
  TrmcCtx(..), GDispCtx(..), gapU, Emit, packageMode, unitMode
}
import backend.llvm_emit_text.{
  fnAttrs, freshLocal, freshReg, beginDefine, emit, DefineSite(..),
  defineHeader, closeDefine
}
import backend.llvm_emit_types.{LTy(..), FnSig(..)}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{CallConvention(..), Prototype(..)}
import backend.trmc_analysis.{
  SelfRef(..), DispGroup, dispRootOf, dispMembersOf, dispEntriesOf,
  clauseArityOf
}
import frontend.ast.{Pat(..), Loc}
import ir.core_ir.{CExpr, CBind(..)}
import list.{drop, take}
import support.ordmap.{OrdMap, omInsert, omLookup, omFromPairs, omEmpty}
import support.util.{contains, startsWith}

-- The `; tmc: <fn> <mode>` comment of each function emitted as a loop, the peer of
-- wasm's `wTmcMarker`: test/tmc_census.sh reads both to compare the two emitters'
-- choices.
export
tmcMarker : Emit -> String -> String -> Unit
tmcMarker e sym mode =
  let name =
    if startsWith "mdk.impl." sym then
      "impl." ++ stringSlice 9 (stringLength sym) sym
    else if startsWith "mdk.default." sym then
      "default." ++ stringSlice 12 (stringLength sym) sym
    else
      sym
  emit e "; tmc: \{name} \{mode}"

tmcGroupMarkers : Emit -> String -> List String -> Unit
tmcGroupMarkers e root xs0 = go xs0
  where
    go [] = ()
    go (m :: rest) =
      let _ =
        if m == root then
          tmcMarker e m "group-root"
        else
          tmcMarker e m ("group:" ++ root)
      go rest

export
emitTrmcFn : Emit ->
  String ->
  Int ->
  List LTy ->
  List (List Pat, CExpr) ->
  Bool ->
  List Pat ->
  CExpr ->
  Loc ->
  Unit
emitTrmcFn e name arity ptys clauses single singlePats singleBody site =
  tmcMarker e name "trmc"
  emitTrmcHeader e (LN.llvmName (LN.LUserFunction name)) arity (fnAttrs e name)
  emitTrmcLoopBody
    e
    (SelfByVar name)
    arity
    ptys
    clauses
    single
    singlePats
    singleBody
    site
  closeDefine e
  emit e ""

-- emit the `define` header + entry label for a TRMC define.  `defineName` is the
-- bare symbol (`mdk_<name>` for a top-level fn, `mdk_impl_<tag>_<method>` for a
-- dispatched impl method).  The caller emits the closing `}` (the impl path's
-- emitGroup already brackets the define).  [attrs] is the define's function
-- attributes (`fnAttrs`), empty for an impl method.
export
emitTrmcHeader : Emit -> String -> Int -> String -> Unit
emitTrmcHeader e defineName arity attrs =
  let _ = beginDefine e
  defineHeader
    e
    TopLevelDefine
    defineName
    (FuncProto TailCC "i64" (implParamDecls arity 0) attrs)
  emit e "entry:"

-- the REUSABLE TRMC loop body (assumes `define`+`entry:` already emitted; does NOT
-- emit the closing `}`).  Sets up the result hole + mutable destination slot +
-- mutable param slots, jumps to the loop head, reloads the params, runs the
-- ordinary param dispatch (single-clause: CIf-tail descent; multi-clause: the
-- decision-tree clause chain) with the LEAVES redirected via `e.trmcCtx` (TrmcOn
-- carries the SelfRef so the cons/ctor leaf recognises the self-call — a CVar for
-- a top-level fn, a CMethod for a dispatched impl method), then emits the exit
-- block (load hole, ret).  `self` is the SelfRef the loop recurses on; `slotTys`
-- types each reloaded `aK` scrutinee word (top-level: inferred sig types, padded
-- with LTInt; impl: receiver type at the impl positions, LTInt elsewhere).
export
emitTrmcLoopBody : Emit ->
  SelfRef ->
  Int ->
  List LTy ->
  List (List Pat, CExpr) ->
  Bool ->
  List Pat ->
  CExpr ->
  Loc ->
  Unit
emitTrmcLoopBody e self arity slotTys clauses single singlePats singleBody site =
  let hole = freshReg e
  emit e ("  " ++ hole ++ " = alloca i64")
  let destSlot = freshReg e
  emit e ("  " ++ destSlot ++ " = alloca ptr")
  emit e "  store ptr \{hole}, ptr \{destSlot}"
  let pslots = trmcEmitParamSlots e arity 0
  let loopL = "trmcloop" ++ intToString (freshLocal e)
  let exitL = "trmcexit" ++ intToString (freshLocal e)
  emit e ("  br label %" ++ loopL)
  emit e (loopL ++ ":")
  let reloaded = trmcReloadParams e pslots slotTys 0
  let saved = !e.trmcCtx
  e.trmcCtx := TrmcOn self arity destSlot loopL exitL pslots
  trmcEmitDispatch
    e
    reloaded
    arity
    clauses
    single
    singlePats
    reloaded
    singleBody
    site
  e.trmcCtx := saved
  emit e (exitL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{hole}"
  emit e ("  ret i64 " ++ r)

-- one mutable `alloca i64` param slot per arg, seeded from %argK; returns the slot
-- registers in order.
trmcEmitParamSlots : Emit -> Int -> Int -> List String
trmcEmitParamSlots e arity i0 = go i0
  where
    go i
      | i >= arity = []
      | otherwise =
        let slot = freshReg e
        emit e ("  " ++ slot ++ " = alloca i64")
        emit e "  store i64 %arg\{intToString i}, ptr \{slot}"
        slot :: go (i + 1)

-- reload each param slot into a fresh reg at the loop head, binding the synthetic
-- `aK` scrutinee name (the name emitClauseTree's scrutinee tuple uses) to the
-- loaded word at the fn's inferred param type.  In parameter order, because
-- `trmcRenameEnv` matches it with the clause's patterns by position.
trmcReloadParams : Emit ->
  List String ->
  List LTy ->
  Int ->
  List (String, (String, LTy))
trmcReloadParams _ [] _ _ = []
trmcReloadParams e (slot :: rest) tys i =
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  let ty = match tys
    t :: _ => t
    [] => LTInt
  (clauseParamName i, (r, ty)) :: trmcReloadParams e rest (drop 1 tys) (i + 1)

-- run the in-loop param dispatch.  Single-clause (all-PVar params): rename the
-- reloaded `aK` env to the clause's PVar names and descend the body in tail
-- position (emitTrmcBody).  Multi-clause: reuse emitClauseTree's decision-tree
-- chain verbatim — its emitLeaf is TRMC-aware via `e.trmcCtx`.
trmcEmitDispatch : Emit ->
  List (String, (String, LTy)) ->
  Int ->
  List (List Pat, CExpr) ->
  Bool ->
  List Pat ->
  List (String, (String, LTy)) ->
  CExpr ->
  Loc ->
  Unit
trmcEmitDispatch e reloaded arity clauses single singlePats aenv singleBody site =
  if single then
    let env = trmcRenameEnv singlePats aenv
    emitTrmcBody e env singleBody
  else
    emitClauseTree e (omFromPairs reloaded omEmpty) arity clauses "" site

-- The clause's variables, by name, over the reloaded words, matched by position.
trmcRenameEnv : List Pat -> List (String, (String, LTy)) -> OrdMap (String, LTy)
trmcRenameEnv [] _ = omEmpty
trmcRenameEnv ((PVar x _ _) :: ps) ((_, op) :: rest) =
  omInsert x op (trmcRenameEnv ps rest)
trmcRenameEnv (_ :: ps) (_ :: rest) = trmcRenameEnv ps rest
trmcRenameEnv _ [] = omEmpty

-- the group define a member's bind position emits: the whole group for the root
-- (with the census markers), the group entered at the member for an entry, and
-- nothing for any other member.  A library package has a row for every binding,
-- so each of its members is an entry.
export
emitGDispFor : Emit -> DispGroup -> String -> Unit
emitGDispFor e grp name =
  if packageMode e.input || unitMode e.input || hasGroupDefine grp name then
    if dispRootOf grp == name then tmcGroupMarkers e name (dispMembersOf grp)
    emitGDispGroup e grp name

hasGroupDefine : DispGroup -> String -> Bool
hasGroupDefine grp name =
  dispRootOf grp == name || contains name (dispEntriesOf grp)

-- emit the whole group define as `@mdk_<entry>` with the entry member's real
-- params, starting at that member's block.  U = max member arity shared slots;
-- slots 0..entryArity seed from %argK, the rest from 0 (never read before a
-- store — zeroed only so no undef load exists).
emitGDispGroup : Emit -> DispGroup -> String -> Unit
emitGDispGroup e grp entry =
  let root = dispRootOf grp
  let members = dispMembersOf grp
  let entryArity = gDispFnArity e entry
  let u = gDispMaxArity e members 0
  emitTrmcHeader
    e
    (LN.llvmName (LN.LUserFunction entry))
    entryArity
    (fnAttrs e entry)
  let uslots = gDispEmitSlots e u entryArity 0
  let hole = freshReg e
  emit e ("  " ++ hole ++ " = alloca i64")
  let destSlot = freshReg e
  emit e ("  " ++ destSlot ++ " = alloca ptr")
  emit e "  store ptr \{hole}, ptr \{destSlot}"
  let exitL = "gdispexit" ++ intToString (freshLocal e)
  emit e ("  br label %" ++ gDispLabel entry)
  let saved = !e.gDispCtx
  e.gDispCtx := GDispOn root members uslots destSlot exitL
  emitGDispMembers e members
  e.gDispCtx := saved
  emit e (exitL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{hole}"
  emit e ("  ret i64 " ++ r)
  closeDefine e
  emit e ""

-- one shared `alloca i64` slot per uniform param position, seeded from the
-- entry's %argK (< entryArity) or 0.
gDispEmitSlots : Emit -> Int -> Int -> Int -> List String
gDispEmitSlots e u entryArity i0 = go i0
  where
    go i
      | i >= u = []
      | otherwise =
        let slot = freshReg e
        emit e ("  " ++ slot ++ " = alloca i64")
        let seed = if i < entryArity then "%arg" ++ intToString i else "0"
        emit e "  store i64 \{seed}, ptr \{slot}"
        slot :: go (i + 1)

gDispMaxArity : Emit -> List String -> Int -> Int
gDispMaxArity _ [] acc = acc
gDispMaxArity e (m :: rest) acc =
  let a = gDispFnArity e m
  gDispMaxArity e rest (maxInt a acc)

emitGDispMembers : Emit -> List String -> Unit
emitGDispMembers _ [] = ()
emitGDispMembers e (m :: rest) =
  match omLookup m !e.gDispBindMap
    Some b => emitGDispMember e b
    None => gapU e ("(b') group member without a bind: " ++ m)
  emitGDispMembers e rest

-- a member's entry block: reload its arity-many slots (typed from its inferred
-- sig, LTInt-padded — the same trmcReloadParams the Stage-1 loop head uses,
-- binding the synthetic `$aK` scrutinee names), then run the ordinary dispatch:
-- a single all-PVar clause descends its body directly (emitGDispBody); anything
-- else reuses emitClauseTree verbatim (its emitLeaf/emitGuardedArm are
-- gDispCtx-aware).  Each member's clause chain is emitted with "" as its outer
-- fallthrough (each member manages its own fallthroughs).
emitGDispMember : Emit -> CBind -> Unit
emitGDispMember e (CBind name clauses site _) = match !e.gDispCtx
  GDispOff => gapU e "(b') member emit with no active group context"
  GDispOn _ _ uslots _ _ =>
    let arity = clauseArityOf clauses
    let ptys = match sigLookup e name
      Some (FnSig ts _) => ts
      None => []
    emit e (gDispLabel name ++ ":")
    let reloaded = trmcReloadParams e (take arity uslots) ptys 0
    let pairs = clausePairs clauses
    match pairs
      [(pats, body)] =>
        if allPVar pats then
          emitGDispBody e (trmcRenameEnv pats reloaded) (siteFtBody e site body)
        else
          emitClauseTree e (omFromPairs reloaded omEmpty) arity pairs "" site
      _ => emitClauseTree e (omFromPairs reloaded omEmpty) arity pairs "" site
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_dest") ((mem "gDispFnArity" false) (mem "gDispLabel" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitClauseTree" false) (mem "emitTrmcBody" false) (mem "emitGDispBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "clauseParamName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "maxInt" false) (mem "clausePairs" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteFtBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "gapU" false) (mem "Emit" false) (mem "packageMode" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "fnAttrs" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "closeDefine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "DispGroup" false) (mem "dispRootOf" false) (mem "dispMembersOf" false) (mem "dispEntriesOf" false) (mem "clauseArityOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CBind" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DTypeSig true "tmcMarker" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "tmcMarker" ((PVar "e") (PVar "sym") (PVar "mode")) (EBlock (DoLet false false (PVar "name") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "mdk.impl."))) (EVar "sym")) (EBinOp "++" (ELit (LString "impl.")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "sym"))) (EVar "sym"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "mdk.default."))) (EVar "sym")) (EBinOp "++" (ELit (LString "default.")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 12))) (EApp (EVar "stringLength") (EVar "sym"))) (EVar "sym"))) (EVar "sym")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; tmc: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString "")))))))
(DTypeSig false "tmcGroupMarkers" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "tmcGroupMarkers" ((PVar "e") (PVar "root") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoLet false false PWild (EIf (EBinOp "==" (EVar "m") (EVar "root")) (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "m")) (ELit (LString "group-root"))) (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "m")) (EBinOp "++" (ELit (LString "group:")) (EVar "root"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "emitTrmcFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))))))
(DFunDef false "emitTrmcFn" ((PVar "e") (PVar "name") (PVar "arity") (PVar "ptys") (PVar "clauses") (PVar "single") (PVar "singlePats") (PVar "singleBody") (PVar "site")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "name")) (ELit (LString "trmc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrmcHeader") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "arity")) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcLoopBody") (EVar "e")) (EApp (EVar "SelfByVar") (EVar "name"))) (EVar "arity")) (EVar "ptys")) (EVar "clauses")) (EVar "single")) (EVar "singlePats")) (EVar "singleBody")) (EVar "site"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig true "emitTrmcHeader" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitTrmcHeader" ((PVar "e") (PVar "defineName") (PVar "arity") (PVar "attrs")) (EBlock (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "defineName")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0)))) (EVar "attrs")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:"))))))
(DTypeSig true "emitTrmcLoopBody" (TyFun (TyCon "Emit") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))))))
(DFunDef false "emitTrmcLoopBody" ((PVar "e") (PVar "self") (PVar "arity") (PVar "slotTys") (PVar "clauses") (PVar "single") (PVar "singlePats") (PVar "singleBody") (PVar "site")) (EBlock (DoLet false false (PVar "hole") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "hole")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "destSlot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "destSlot")) (ELit (LString " = alloca ptr"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr ")) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoLet false false (PVar "pslots") (EApp (EApp (EApp (EVar "trmcEmitParamSlots") (EVar "e")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "loopL") (EBinOp "++" (ELit (LString "trmcloop")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "exitL") (EBinOp "++" (ELit (LString "trmcexit")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "loopL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "loopL") (ELit (LString ":"))))) (DoLet false false (PVar "reloaded") (EApp (EApp (EApp (EApp (EVar "trmcReloadParams") (EVar "e")) (EVar "pslots")) (EVar "slotTys")) (ELit (LInt 0)))) (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TrmcOn") (EVar "self")) (EVar "arity")) (EVar "destSlot")) (EVar "loopL")) (EVar "exitL")) (EVar "pslots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trmcEmitDispatch") (EVar "e")) (EVar "reloaded")) (EVar "arity")) (EVar "clauses")) (EVar "single")) (EVar "singlePats")) (EVar "reloaded")) (EVar "singleBody")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "exitL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))
(DTypeSig false "trmcEmitParamSlots" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "trmcEmitParamSlots" ((PVar "e") (PVar "arity") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 %arg")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EBinOp "::" (EVar "slot") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "trmcReloadParams" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "trmcReloadParams" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "trmcReloadParams" ((PVar "e") (PCons (PVar "slot") (PVar "rest")) (PVar "tys") (PVar "i")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoLet false false (PVar "ty") (EMatch (EVar "tys") (arm (PCons (PVar "t") PWild) () (EVar "t")) (arm (PList) () (EVar "LTInt")))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "clauseParamName") (EVar "i")) (ETuple (EVar "r") (EVar "ty"))) (EApp (EApp (EApp (EApp (EVar "trmcReloadParams") (EVar "e")) (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "tys"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "trmcEmitDispatch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))))))
(DFunDef false "trmcEmitDispatch" ((PVar "e") (PVar "reloaded") (PVar "arity") (PVar "clauses") (PVar "single") (PVar "singlePats") (PVar "aenv") (PVar "singleBody") (PVar "site")) (EIf (EVar "single") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "trmcRenameEnv") (EVar "singlePats")) (EVar "aenv"))) (DoExpr (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "singleBody")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseTree") (EVar "e")) (EApp (EApp (EVar "omFromPairs") (EVar "reloaded")) (EVar "omEmpty"))) (EVar "arity")) (EVar "clauses")) (ELit (LString ""))) (EVar "site"))))
(DTypeSig false "trmcRenameEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "trmcRenameEnv" ((PList) PWild) (EVar "omEmpty"))
(DFunDef false "trmcRenameEnv" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "ps")) (PCons (PTuple PWild (PVar "op")) (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "op")) (EApp (EApp (EVar "trmcRenameEnv") (EVar "ps")) (EVar "rest"))))
(DFunDef false "trmcRenameEnv" ((PCons PWild (PVar "ps")) (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "trmcRenameEnv") (EVar "ps")) (EVar "rest")))
(DFunDef false "trmcRenameEnv" (PWild (PList)) (EVar "omEmpty"))
(DTypeSig true "emitGDispFor" (TyFun (TyCon "Emit") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitGDispFor" ((PVar "e") (PVar "grp") (PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input"))) (EApp (EApp (EVar "hasGroupDefine") (EVar "grp")) (EVar "name"))) (EBlock (DoExpr (EIf (EBinOp "==" (EApp (EVar "dispRootOf") (EVar "grp")) (EVar "name")) (EApp (EApp (EApp (EVar "tmcGroupMarkers") (EVar "e")) (EVar "name")) (EApp (EVar "dispMembersOf") (EVar "grp"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispGroup") (EVar "e")) (EVar "grp")) (EVar "name")))) (ELit LUnit)))
(DTypeSig false "hasGroupDefine" (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasGroupDefine" ((PVar "grp") (PVar "name")) (EBinOp "||" (EBinOp "==" (EApp (EVar "dispRootOf") (EVar "grp")) (EVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "dispEntriesOf") (EVar "grp")))))
(DTypeSig false "emitGDispGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitGDispGroup" ((PVar "e") (PVar "grp") (PVar "entry")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoLet false false (PVar "members") (EApp (EVar "dispMembersOf") (EVar "grp"))) (DoLet false false (PVar "entryArity") (EApp (EApp (EVar "gDispFnArity") (EVar "e")) (EVar "entry"))) (DoLet false false (PVar "u") (EApp (EApp (EApp (EVar "gDispMaxArity") (EVar "e")) (EVar "members")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrmcHeader") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "entry")))) (EVar "entryArity")) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "entry")))) (DoLet false false (PVar "uslots") (EApp (EApp (EApp (EApp (EVar "gDispEmitSlots") (EVar "e")) (EVar "u")) (EVar "entryArity")) (ELit (LInt 0)))) (DoLet false false (PVar "hole") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "hole")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "destSlot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "destSlot")) (ELit (LString " = alloca ptr"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr ")) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoLet false false (PVar "exitL") (EBinOp "++" (ELit (LString "gdispexit")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EApp (EVar "gDispLabel") (EVar "entry"))))) (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EApp (EApp (EApp (EApp (EApp (EVar "GDispOn") (EVar "root")) (EVar "members")) (EVar "uslots")) (EVar "destSlot")) (EVar "exitL")))) (DoExpr (EApp (EApp (EVar "emitGDispMembers") (EVar "e")) (EVar "members"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "exitL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "gDispEmitSlots" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gDispEmitSlots" ((PVar "e") (PVar "u") (PVar "entryArity") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "u")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "seed") (EIf (EBinOp "<" (EVar "i") (EVar "entryArity")) (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "0")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "seed"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EBinOp "::" (EVar "slot") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "gDispMaxArity" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "gDispMaxArity" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "gDispMaxArity" ((PVar "e") (PCons (PVar "m") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "gDispFnArity") (EVar "e")) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "gDispMaxArity") (EVar "e")) (EVar "rest")) (EApp (EApp (EVar "maxInt") (EVar "a")) (EVar "acc"))))))
(DTypeSig false "emitGDispMembers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitGDispMembers" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGDispMembers" ((PVar "e") (PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EUnOp "!" (EFieldAccess (EVar "e") "gDispBindMap"))) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "emitGDispMember") (EVar "e")) (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (ELit (LString "(b') group member without a bind: ")) (EVar "m")))))) (DoExpr (EApp (EApp (EVar "emitGDispMembers") (EVar "e")) (EVar "rest")))))
(DTypeSig false "emitGDispMember" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyCon "Unit"))))
(DFunDef false "emitGDispMember" ((PVar "e") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild)) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx")) (arm (PCon "GDispOff") () (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "(b') member emit with no active group context")))) (arm (PCon "GDispOn" PWild PWild (PVar "uslots") PWild PWild) () (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EApp (EVar "gDispLabel") (EVar "name")) (ELit (LString ":"))))) (DoLet false false (PVar "reloaded") (EApp (EApp (EApp (EApp (EVar "trmcReloadParams") (EVar "e")) (EApp (EApp (EVar "take") (EVar "arity")) (EVar "uslots"))) (EVar "ptys")) (ELit (LInt 0)))) (DoLet false false (PVar "pairs") (EApp (EVar "clausePairs") (EVar "clauses"))) (DoExpr (EMatch (EVar "pairs") (arm (PList (PTuple (PVar "pats") (PVar "body"))) () (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EApp (EApp (EVar "trmcRenameEnv") (EVar "pats")) (EVar "reloaded"))) (EApp (EApp (EApp (EVar "siteFtBody") (EVar "e")) (EVar "site")) (EVar "body"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseTree") (EVar "e")) (EApp (EApp (EVar "omFromPairs") (EVar "reloaded")) (EVar "omEmpty"))) (EVar "arity")) (EVar "pairs")) (ELit (LString ""))) (EVar "site")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseTree") (EVar "e")) (EApp (EApp (EVar "omFromPairs") (EVar "reloaded")) (EVar "omEmpty"))) (EVar "arity")) (EVar "pairs")) (ELit (LString ""))) (EVar "site")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_dest") ((mem "gDispFnArity" false) (mem "gDispLabel" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitClauseTree" false) (mem "emitTrmcBody" false) (mem "emitGDispBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "clauseParamName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "maxInt" false) (mem "clausePairs" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteFtBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "gapU" false) (mem "Emit" false) (mem "packageMode" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "fnAttrs" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "closeDefine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "DispGroup" false) (mem "dispRootOf" false) (mem "dispMembersOf" false) (mem "dispEntriesOf" false) (mem "clauseArityOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CBind" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DTypeSig true "tmcMarker" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "tmcMarker" ((PVar "e") (PVar "sym") (PVar "mode")) (EBlock (DoLet false false (PVar "name") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "mdk.impl."))) (EVar "sym")) (EBinOp "++" (ELit (LString "impl.")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "sym"))) (EVar "sym"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "mdk.default."))) (EVar "sym")) (EBinOp "++" (ELit (LString "default.")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 12))) (EApp (EVar "stringLength") (EVar "sym"))) (EVar "sym"))) (EVar "sym")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; tmc: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString "")))))))
(DTypeSig false "tmcGroupMarkers" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "tmcGroupMarkers" ((PVar "e") (PVar "root") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoLet false false PWild (EIf (EBinOp "==" (EVar "m") (EVar "root")) (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "m")) (ELit (LString "group-root"))) (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "m")) (EBinOp "++" (ELit (LString "group:")) (EVar "root"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "emitTrmcFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))))))
(DFunDef false "emitTrmcFn" ((PVar "e") (PVar "name") (PVar "arity") (PVar "ptys") (PVar "clauses") (PVar "single") (PVar "singlePats") (PVar "singleBody") (PVar "site")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "name")) (ELit (LString "trmc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrmcHeader") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "arity")) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcLoopBody") (EVar "e")) (EApp (EVar "SelfByVar") (EVar "name"))) (EVar "arity")) (EVar "ptys")) (EVar "clauses")) (EVar "single")) (EVar "singlePats")) (EVar "singleBody")) (EVar "site"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig true "emitTrmcHeader" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitTrmcHeader" ((PVar "e") (PVar "defineName") (PVar "arity") (PVar "attrs")) (EBlock (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "defineName")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0)))) (EVar "attrs")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:"))))))
(DTypeSig true "emitTrmcLoopBody" (TyFun (TyCon "Emit") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))))))
(DFunDef false "emitTrmcLoopBody" ((PVar "e") (PVar "self") (PVar "arity") (PVar "slotTys") (PVar "clauses") (PVar "single") (PVar "singlePats") (PVar "singleBody") (PVar "site")) (EBlock (DoLet false false (PVar "hole") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "hole")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "destSlot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "destSlot")) (ELit (LString " = alloca ptr"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr ")) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoLet false false (PVar "pslots") (EApp (EApp (EApp (EVar "trmcEmitParamSlots") (EVar "e")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "loopL") (EBinOp "++" (ELit (LString "trmcloop")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "exitL") (EBinOp "++" (ELit (LString "trmcexit")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "loopL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "loopL") (ELit (LString ":"))))) (DoLet false false (PVar "reloaded") (EApp (EApp (EApp (EApp (EVar "trmcReloadParams") (EVar "e")) (EVar "pslots")) (EVar "slotTys")) (ELit (LInt 0)))) (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TrmcOn") (EVar "self")) (EVar "arity")) (EVar "destSlot")) (EVar "loopL")) (EVar "exitL")) (EVar "pslots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trmcEmitDispatch") (EVar "e")) (EVar "reloaded")) (EVar "arity")) (EVar "clauses")) (EVar "single")) (EVar "singlePats")) (EVar "reloaded")) (EVar "singleBody")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "exitL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))
(DTypeSig false "trmcEmitParamSlots" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "trmcEmitParamSlots" ((PVar "e") (PVar "arity") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 %arg")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EBinOp "::" (EVar "slot") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "trmcReloadParams" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "trmcReloadParams" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "trmcReloadParams" ((PVar "e") (PCons (PVar "slot") (PVar "rest")) (PVar "tys") (PVar "i")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoLet false false (PVar "ty") (EMatch (EVar "tys") (arm (PCons (PVar "t") PWild) () (EVar "t")) (arm (PList) () (EVar "LTInt")))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "clauseParamName") (EVar "i")) (ETuple (EVar "r") (EVar "ty"))) (EApp (EApp (EApp (EApp (EVar "trmcReloadParams") (EVar "e")) (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "tys"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "trmcEmitDispatch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))))))
(DFunDef false "trmcEmitDispatch" ((PVar "e") (PVar "reloaded") (PVar "arity") (PVar "clauses") (PVar "single") (PVar "singlePats") (PVar "aenv") (PVar "singleBody") (PVar "site")) (EIf (EVar "single") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "trmcRenameEnv") (EVar "singlePats")) (EVar "aenv"))) (DoExpr (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "singleBody")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseTree") (EVar "e")) (EApp (EApp (EVar "omFromPairs") (EVar "reloaded")) (EVar "omEmpty"))) (EVar "arity")) (EVar "clauses")) (ELit (LString ""))) (EVar "site"))))
(DTypeSig false "trmcRenameEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "trmcRenameEnv" ((PList) PWild) (EVar "omEmpty"))
(DFunDef false "trmcRenameEnv" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "ps")) (PCons (PTuple PWild (PVar "op")) (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "op")) (EApp (EApp (EVar "trmcRenameEnv") (EVar "ps")) (EVar "rest"))))
(DFunDef false "trmcRenameEnv" ((PCons PWild (PVar "ps")) (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "trmcRenameEnv") (EVar "ps")) (EVar "rest")))
(DFunDef false "trmcRenameEnv" (PWild (PList)) (EVar "omEmpty"))
(DTypeSig true "emitGDispFor" (TyFun (TyCon "Emit") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitGDispFor" ((PVar "e") (PVar "grp") (PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input"))) (EApp (EApp (EVar "hasGroupDefine") (EVar "grp")) (EVar "name"))) (EBlock (DoExpr (EIf (EBinOp "==" (EApp (EVar "dispRootOf") (EVar "grp")) (EVar "name")) (EApp (EApp (EApp (EVar "tmcGroupMarkers") (EVar "e")) (EVar "name")) (EApp (EVar "dispMembersOf") (EVar "grp"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispGroup") (EVar "e")) (EVar "grp")) (EVar "name")))) (ELit LUnit)))
(DTypeSig false "hasGroupDefine" (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasGroupDefine" ((PVar "grp") (PVar "name")) (EBinOp "||" (EBinOp "==" (EApp (EVar "dispRootOf") (EVar "grp")) (EVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "dispEntriesOf") (EVar "grp")))))
(DTypeSig false "emitGDispGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitGDispGroup" ((PVar "e") (PVar "grp") (PVar "entry")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoLet false false (PVar "members") (EApp (EVar "dispMembersOf") (EVar "grp"))) (DoLet false false (PVar "entryArity") (EApp (EApp (EVar "gDispFnArity") (EVar "e")) (EVar "entry"))) (DoLet false false (PVar "u") (EApp (EApp (EApp (EVar "gDispMaxArity") (EVar "e")) (EVar "members")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrmcHeader") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "entry")))) (EVar "entryArity")) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "entry")))) (DoLet false false (PVar "uslots") (EApp (EApp (EApp (EApp (EVar "gDispEmitSlots") (EVar "e")) (EVar "u")) (EVar "entryArity")) (ELit (LInt 0)))) (DoLet false false (PVar "hole") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "hole")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "destSlot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "destSlot")) (ELit (LString " = alloca ptr"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr ")) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoLet false false (PVar "exitL") (EBinOp "++" (ELit (LString "gdispexit")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EApp (EVar "gDispLabel") (EVar "entry"))))) (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EApp (EApp (EApp (EApp (EApp (EVar "GDispOn") (EVar "root")) (EVar "members")) (EVar "uslots")) (EVar "destSlot")) (EVar "exitL")))) (DoExpr (EApp (EApp (EVar "emitGDispMembers") (EVar "e")) (EVar "members"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "exitL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "hole"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "gDispEmitSlots" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gDispEmitSlots" ((PVar "e") (PVar "u") (PVar "entryArity") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "u")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "seed") (EIf (EBinOp "<" (EVar "i") (EVar "entryArity")) (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "0")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "seed"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EBinOp "::" (EVar "slot") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "gDispMaxArity" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "gDispMaxArity" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "gDispMaxArity" ((PVar "e") (PCons (PVar "m") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "gDispFnArity") (EVar "e")) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "gDispMaxArity") (EVar "e")) (EVar "rest")) (EApp (EApp (EVar "maxInt") (EVar "a")) (EVar "acc"))))))
(DTypeSig false "emitGDispMembers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitGDispMembers" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGDispMembers" ((PVar "e") (PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EUnOp "!" (EFieldAccess (EVar "e") "gDispBindMap"))) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "emitGDispMember") (EVar "e")) (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (ELit (LString "(b') group member without a bind: ")) (EVar "m")))))) (DoExpr (EApp (EApp (EVar "emitGDispMembers") (EVar "e")) (EVar "rest")))))
(DTypeSig false "emitGDispMember" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyCon "Unit"))))
(DFunDef false "emitGDispMember" ((PVar "e") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild)) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx")) (arm (PCon "GDispOff") () (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "(b') member emit with no active group context")))) (arm (PCon "GDispOn" PWild PWild (PVar "uslots") PWild PWild) () (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EApp (EVar "gDispLabel") (EVar "name")) (ELit (LString ":"))))) (DoLet false false (PVar "reloaded") (EApp (EApp (EApp (EApp (EVar "trmcReloadParams") (EVar "e")) (EApp (EApp (EVar "take") (EVar "arity")) (EVar "uslots"))) (EVar "ptys")) (ELit (LInt 0)))) (DoLet false false (PVar "pairs") (EApp (EVar "clausePairs") (EVar "clauses"))) (DoExpr (EMatch (EVar "pairs") (arm (PList (PTuple (PVar "pats") (PVar "body"))) () (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EApp (EApp (EVar "trmcRenameEnv") (EVar "pats")) (EVar "reloaded"))) (EApp (EApp (EApp (EVar "siteFtBody") (EVar "e")) (EVar "site")) (EVar "body"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseTree") (EVar "e")) (EApp (EApp (EVar "omFromPairs") (EVar "reloaded")) (EVar "omEmpty"))) (EVar "arity")) (EVar "pairs")) (ELit (LString ""))) (EVar "site")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseTree") (EVar "e")) (EApp (EApp (EVar "omFromPairs") (EVar "reloaded")) (EVar "omEmpty"))) (EVar "arity")) (EVar "pairs")) (ELit (LString ""))) (EVar "site")))))))))
