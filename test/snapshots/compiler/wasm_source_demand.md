# META
source_lines=374
stages=DESUGAR,MARK
# SOURCE
-- What a program's source names of the runtime, found in one walk of every body.

import support.symbol_encoding.{encodePair}
import frontend.ast.{Lit(..), Pat(..)}
import ir.core_ir.{
  CBind(..), CClause(..), CExpr(..), CField(..), CGuard(..), CImplEntry(..),
  CImplBody(..), CStmt(..), CArm(..), CHead(..), CTree(..), CTBranch(..),
  isRuntimeBoundHead
}
import ir.extern_types.{ExternDeclFact(..)}
import ir.extern_lower.{externRuntimeKey}
import backend.extern_catalog.{
  WasmUse(..), WasmFamily(..), wasmUses, wasmHostKeys, wasmTupleArities,
  wasmFamily, fileBoundHostKeys
}
import backend.trmc_analysis.{bindName, flattenApp}
import ir.core_walk as CW
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omKeys, omFromNames
}
import support.util.{reverseL, filterList, listLen}
import backend.wasm_core_shapes.{isValBind}
import backend.wasm_host_imports.{JsImport(..)}

-- One walk of every binding and impl body (`wasmDemandOf`).  `uses` holds, once
-- each, the catalog demands (`wasmUses`) of every runtime extern the program
-- names and the demands its literals, collection forms and `++`/`::` make.
-- `refBox` is a `Ref` cell, `divGuard` a `/` or `%`, and `tupleArities` the
-- distinct tuple arities, first seen first.  A name demands what its extern
-- does only where the emitter would lower it as that extern (`DemandScope`), so a
-- binder that shares an extern's name demands nothing.
public export data WasmDemand = WasmDemand {
  uses : List WasmUse,
  refBox : Bool,
  divGuard : Bool,
  tupleArities : List Int,
} deriving (Eq, Debug)

-- ── the wasm demand walk ────────────────────────────────────────────────────

-- the walk's state: the demand so far, newest first, and the host keys and `js`
-- imports seen
data DemandAcc = DemandAcc {
  seenUses : List WasmUse,
  seenKeys : OrdMap Unit,
  seenJs : OrdMap JsImport,
  seenRefBox : Bool,
  seenDivGuard : Bool,
  seenArities : List Int,
}

-- What a bare name denotes where the walk meets it, resolved in the order the
-- wasm emitter resolves it (`emitAppRef`, `emitTailCallW`, `emitVarRefPlain`).
-- A binder in scope is a local, whatever else shares its name.  Otherwise a
-- value reference is a top-level binding of that name, or the `core__`
-- function a bare prelude name stands for, before it is an extern; an applied
-- name is an extern before it is a top-level function, unless only its
-- `core__` function exists.  `topFns` and `topVals` partition the top-level
-- bindings other than `main` as the emitter's own indexes do.  An extern is a
-- user extern with a `js` binding (`jsBinds`: name -> (JS name, heads)) before
-- it is a catalog extern, as in the emitter.
data DemandScope = DemandScope {
  locals : OrdMap Unit,
  topFns : OrdMap Unit,
  topVals : OrdMap Unit,
  jsBinds : OrdMap (String, (List String, String)),
  externFacts : OrdMap ExternDeclFact,
}

export
wasmDemandOf : OrdMap ExternDeclFact ->
  OrdMap (String, (List String, String)) ->
  List CBind ->
  List CImplEntry ->
  (WasmDemand, List String, List JsImport)
wasmDemandOf externFacts jsBinds groups impls =
  let start = DemandAcc {
    seenUses = [],
    seenKeys = omEmpty,
    seenJs = omEmpty,
    seenRefBox = False,
    seenDivGuard = False,
    seenArities = [],
  }
  let tops = filterList (b => bindName b /= "main") groups
  let sc = DemandScope {
    locals = omEmpty,
    topFns =
      omFromNames
        (map bindName (filterList (b => not (isValBind b)) tops))
        omEmpty,
    topVals = omFromNames (map bindName (filterList isValBind tops)) omEmpty,
    jsBinds = jsBinds,
    externFacts = externFacts,
  }
  let acc = fold (dImpl sc) (fold (dBind sc) start groups) impls
  (
    WasmDemand {
      uses = reverseL acc.seenUses,
      refBox = acc.seenRefBox,
      divGuard = acc.seenDivGuard,
      tupleArities = reverseL acc.seenArities,
    },
    omKeys acc.seenKeys,
    filterMap (k => omLookup k acc.seenJs) (omKeys acc.seenJs),
  )

-- `seenUses` holds at most one entry per `WasmUse` constructor, so the scan is
-- bounded.
noteUse : DemandAcc -> WasmUse -> DemandAcc
noteUse acc u =
  if any (== u) acc.seenUses then
    acc
  else
    { acc | seenUses = u :: acc.seenUses }

noteKey : DemandAcc -> String -> DemandAcc
noteKey acc k =
  if omHasKey k acc.seenKeys then
    acc
  else
    { acc | seenKeys = omInsert k () acc.seenKeys }

noteArity : DemandAcc -> Int -> DemandAcc
noteArity acc n =
  if any (== n) acc.seenArities then
    acc
  else
    { acc | seenArities = n :: acc.seenArities }

noteRefBox : DemandAcc -> DemandAcc
noteRefBox acc = if acc.seenRefBox then acc else { acc | seenRefBox = True }

-- a declared bound this target's host holds calls to: it starts no program, so an
-- `Exec` bound is its body alone
isHostBoundHead : String -> Bool
isHostBoundHead name = isRuntimeBoundHead name && name /= "$withExecBound"

-- an occurrence of a name: every demand and host key the catalog lists for it
noteName : DemandAcc -> String -> DemandAcc
noteName acc name
  | isHostBoundHead name = noteFileBound acc
  | otherwise =
    let acc = match wasmFamily name
      Some WasmRefCell => noteRefBox acc
      _ => acc
    fold
      noteArity
      (fold noteKey (fold noteUse acc (wasmUses name)) (wasmHostKeys name))
      (wasmTupleArities name)

-- a name the emitter lowers as an extern: a user `js` binding, else a catalog
-- extern
noteExtern : DemandScope -> DemandAcc -> String -> DemandAcc
noteExtern sc acc name = match omLookup name sc.jsBinds
  None => match externRuntimeKey sc.externFacts name
    Some key => noteName acc key
    None => if isHostBoundHead name then noteFileBound acc else acc
  Some (js, (params, result)) =>
    if omHasKey name acc.seenJs then
      acc
    else
      let imp = JsImport {
        medakaName = name,
        jsName = js,
        params = params,
        result = result,
      }
      noteJsResult
        (fold
          noteJsParam
          { acc | seenJs = omInsert name imp acc.seenJs }
          params)
        result

-- What one parameter head of a `js` import needs (WASM-SEMANTICS section 3.1): a
-- `String` or `Array` crosses on the path channel, an `Array` comes back on the
-- result channel, and a boxed head needs its type.
noteJsParam : DemandAcc -> String -> DemandAcc
noteJsParam acc "String" = fold noteKey (noteUse acc UseStr) jsPathKeys
noteJsParam acc "Array" =
  fold noteKey (noteUse acc UseArray) (jsPathKeys ++ jsResultKeys)
noteJsParam acc head = noteJsBoxed acc head

-- What a `js` import's result head needs: a `String` comes back on the result
-- channel.
noteJsResult : DemandAcc -> String -> DemandAcc
noteJsResult acc "String" = fold noteKey (noteUse acc UseStr) jsResultKeys
noteJsResult acc head = noteJsBoxed acc head

noteJsBoxed : DemandAcc -> String -> DemandAcc
noteJsBoxed acc "Float" = noteUse acc UseFloat
noteJsBoxed acc "U64" = noteUse acc UseU64
noteJsBoxed acc "I64" = noteUse acc UseI64
noteJsBoxed acc _ = acc

jsPathKeys : List String
jsPathKeys = ["mdk_path_reset", "mdk_path_push"]

jsResultKeys : List String
jsResultKeys = ["mdk_result_len", "mdk_result_word"]

-- a declared bound pushes its grant, a cons list of $str elements
noteFileBound : DemandAcc -> DemandAcc
noteFileBound acc =
  fold noteKey (noteUse (noteUse acc UseStr) UseList) fileBoundHostKeys

noteTag : DemandAcc -> String -> DemandAcc
noteTag acc "U64" = noteUse acc UseU64
noteTag acc "I64" = noteUse acc UseI64
noteTag acc _ = acc

-- `++` is runtime-dispatched ($mdk_append): the $str leaf concat and the cons list.
noteBinop : DemandAcc -> String -> DemandAcc
noteBinop acc "++" = noteUse (noteUse (noteUse acc UseStrLeaf) UseStr) UseList
noteBinop acc "::" = noteUse acc UseList
noteBinop acc "/" = { acc | seenDivGuard = True }
noteBinop acc "%" = { acc | seenDivGuard = True }
noteBinop acc _ = acc

-- [sc] with every variable [pats] bind in scope
bindIn : DemandScope -> List Pat -> DemandScope
bindIn sc pats = match flatMap CW.patBinders pats
  [] => sc
  names => { sc | locals = omFromNames names sc.locals }

isLocal : DemandScope -> String -> Bool
isLocal sc x = omHasKey x sc.locals

isCoreFn : DemandScope -> String -> Bool
isCoreFn sc x = omHasKey (encodePair "core" x) sc.topFns

-- a name read as a value
dVar : DemandScope -> DemandAcc -> String -> DemandAcc
dVar sc acc x =
  if isLocal sc x
    || omHasKey x sc.topVals
    || omHasKey x sc.topFns
    || isCoreFn sc x then
    acc
  else
    noteExtern sc acc x

dBind : DemandScope -> DemandAcc -> CBind -> DemandAcc
dBind sc acc (CBind _ clauses _ _) = fold (dClause sc) acc clauses

-- a clause's parameter patterns, then its body with them in scope
dClause : DemandScope -> DemandAcc -> CClause -> DemandAcc
dClause sc acc (CClause pats body) =
  dExpr (bindIn sc pats) (fold dPat acc pats) body

dImpl : DemandScope -> DemandAcc -> CImplEntry -> DemandAcc
dImpl sc acc (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ pats b)) =
  dExpr (bindIn sc pats) (fold dPat acc pats) b
dImpl sc acc (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ pats b)) =
  dExpr (bindIn sc pats) (fold dPat acc pats) b

dExpr : DemandScope -> DemandAcc -> CExpr -> DemandAcc
dExpr sc acc (CList es) = fold (dExpr sc) (noteUse acc UseList) es
dExpr sc acc (CRangeList lo hi _) =
  dExpr sc (dExpr sc (noteUse acc UseList) lo) hi
dExpr sc acc (CTuple es) = fold (dExpr sc) (noteArity acc (listLen es)) es
dExpr sc acc (CArray es) = fold (dExpr sc) (noteUse acc UseArray) es
dExpr sc acc (CRangeArray lo hi _) =
  dExpr sc (dExpr sc (noteUse acc UseArray) lo) hi
dExpr sc acc (CRecord _ fields) = fold (dField sc) acc fields
dExpr sc acc (CFieldAccess ex _ _ _) = dExpr sc acc ex
dExpr sc acc (CRecordUpdate _ base fields) =
  fold (dField sc) (dExpr sc acc base) fields
dExpr sc acc (CVariantUpdate _ base fields) =
  fold (dField sc) (dExpr sc acc base) fields
dExpr sc acc (app@(CApp _ _ _)) =
  let (hd, args) = flattenApp app []
  fold (dExpr sc) (dAppHead sc acc hd) args
dExpr sc acc (CVar x _) = dVar sc acc x
dExpr _ acc (CLit (LFloat _)) = noteUse acc UseFloat
dExpr _ acc (CLit (LU64 _ _)) = noteUse acc UseU64
dExpr _ acc (CLit (LI64 _ _)) = noteUse acc UseI64
dExpr _ acc (CLit (LString _)) = noteUse acc UseStr
dExpr _ acc (CLit (LChar _)) = noteUse acc UseStr
dExpr sc acc (CLam pats b) = dExpr (bindIn sc pats) acc b
dExpr sc acc (CBinPrim op l r tag _) =
  dExpr sc (dExpr sc (noteBinop (noteTag acc tag) op) l) r
dExpr sc acc (CUnOp _ x _ _) = dExpr sc acc x
dExpr sc acc (CIf c t f) = dExpr sc (dExpr sc (dExpr sc acc c) t) f
dExpr sc acc (CLet r pat a b) =
  let inner = bindIn sc [pat]
  dExpr inner (dExpr (if r then inner else sc) (dPat acc pat) a) b
dExpr sc acc (CBlock stmts) = dStmts sc acc stmts
dExpr sc acc (CDecision scrut arms tree) =
  dTree (fold (dArm sc) (dExpr sc acc scrut) arms) tree
dExpr sc acc (CMatch scrut arms) = fold (dArm sc) (dExpr sc acc scrut) arms
dExpr sc acc (CLetGroup binds b) =
  let inner = { sc | locals = omFromNames (map bindName binds) sc.locals }
  dExpr inner (fold (dBind inner) acc binds) b
dExpr _ acc (CLit _ | CMethod _ _ | CDict _ _) = acc
dExpr sc acc (CStatic e) = dExpr sc acc e

-- an applied name: a local is a closure call, a `core__` function a call to it
dAppHead : DemandScope -> DemandAcc -> CExpr -> DemandAcc
dAppHead sc acc (CVar f _) =
  if isLocal sc f || not (omHasKey f sc.topFns) && isCoreFn sc f then
    acc
  else
    noteExtern sc acc f
dAppHead sc acc h = dExpr sc acc h

dField : DemandScope -> DemandAcc -> CField -> DemandAcc
dField sc acc (CField _ _ e) = dExpr sc acc e

-- an arm's pattern binds its guards and body; a `Pat <- e` guard binds the
-- guards after it and the body
dArm : DemandScope -> DemandAcc -> CArm -> DemandAcc
dArm sc acc (CArm pat guards body) =
  dGuarded (bindIn sc [pat]) (dPat acc pat) guards body
dArm sc acc (CArmAlt pat guards _) =
  dGuards (bindIn sc [pat]) (dPat acc pat) guards

dGuards : DemandScope -> DemandAcc -> List CGuard -> DemandAcc
dGuards _ acc [] = acc
dGuards sc acc ((CGBool g) :: rest) = dGuards sc (dExpr sc acc g) rest
dGuards sc acc ((CGBind p e) :: rest) =
  dGuards (bindIn sc [p]) (dExpr sc (dPat acc p) e) rest

dGuarded : DemandScope -> DemandAcc -> List CGuard -> CExpr -> DemandAcc
dGuarded sc acc [] body = dExpr sc acc body
dGuarded sc acc ((CGBool g) :: rest) body =
  dGuarded sc (dExpr sc acc g) rest body
dGuarded sc acc ((CGBind p e) :: rest) body =
  dGuarded (bindIn sc [p]) (dExpr sc (dPat acc p) e) rest body

-- a block's `let` binds the statements after it, and its own right side when
-- it is `rec`
dStmts : DemandScope -> DemandAcc -> List CStmt -> DemandAcc
dStmts _ acc [] = acc
dStmts sc acc ((CSExpr e) :: rest) = dStmts sc (dExpr sc acc e) rest
dStmts sc acc ((CSLet r pat e) :: rest) =
  let inner = bindIn sc [pat]
  dStmts inner (dExpr (if r then inner else sc) (dPat acc pat) e) rest
dStmts sc acc ((CSAssign _ e) :: rest) = dStmts sc (dExpr sc acc e) rest

-- a pattern's collection heads: a cons or list pattern is a list, a tuple
-- pattern its arity
dPat : DemandAcc -> Pat -> DemandAcc
dPat acc (PCons h t) = dPat (dPat (noteUse acc UseList) h) t
dPat acc (PList ps) = fold dPat (noteUse acc UseList) ps
dPat acc (PTuple ps) = fold dPat (noteArity acc (listLen ps)) ps
dPat acc (PCon _ _ args) = fold dPat acc args
dPat acc (PAs _ _ _ p) = dPat acc p
-- `PRec` of a declared record is rewritten to `PCon` (`rewriteProgramRecPats`),
-- `POr` is expanded into arm candidates (`lowerOrArms`) and desugar lifts `PAnn`
-- out, so none of them reaches a backend.
dPat acc (PVar _ _ _ | PWild | PLit _ | PRng _ _ _ | PRec _ _ _ _ | POr _ | PAnn _ _ | PLoc _ _) =
  acc

-- a decision tree's switch heads, the lowered shape of list and tuple patterns
dTree : DemandAcc -> CTree -> DemandAcc
dTree acc (CTGuard _ fail) = dTree acc fail
dTree acc (CTDrop sub) = dTree acc sub
dTree acc (CTSwitch branches dft) = dTree (fold dBranch acc branches) dft
dTree acc _ = acc

dBranch : DemandAcc -> CTBranch -> DemandAcc
dBranch acc (CTBranch h sub) = dTree (dSwitchHead acc h) sub

dSwitchHead : DemandAcc -> CHead -> DemandAcc
dSwitchHead acc HCons = noteUse acc UseList
dSwitchHead acc HNil = noteUse acc UseList
dSwitchHead acc (HTuple n) = noteArity acc n
dSwitchHead acc _ = acc

export
hasUse : WasmDemand -> WasmUse -> Bool
hasUse demand u = any (== u) demand.uses
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CStmt" true) (mem "CArm" true) (mem "CHead" true) (mem "CTree" true) (mem "CTBranch" true) (mem "isRuntimeBoundHead" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "WasmFamily" true) (mem "wasmUses" false) (mem "wasmHostKeys" false) (mem "wasmTupleArities" false) (mem "wasmFamily" false) (mem "fileBoundHostKeys" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false) (mem "flattenApp" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true))))
(DData Public "WasmDemand" () ((variant "WasmDemand" (ConNamed (field "uses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "refBox" (TyCon "Bool")) (field "divGuard" (TyCon "Bool")) (field "tupleArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "WasmDemand")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) (PRec "WasmDemand" ((rf "uses" (PVar "$der$b0")) (rf "refBox" (PVar "$der$b1")) (rf "divGuard" (PVar "$der$b2")) (rf "tupleArities" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "WasmDemand")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WasmDemand {")) (ELit (LString " uses = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", refBox = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", divGuard = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tupleArities = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Private "DemandAcc" () ((variant "DemandAcc" (ConNamed (field "seenUses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "seenKeys" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "seenJs" (TyApp (TyCon "OrdMap") (TyCon "JsImport"))) (field "seenRefBox" (TyCon "Bool")) (field "seenDivGuard" (TyCon "Bool")) (field "seenArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Private "DemandScope" () ((variant "DemandScope" (ConNamed (field "locals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topVals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "jsBinds" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")))))) ())
(DTypeSig true "wasmDemandOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyTuple (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "JsImport"))))))))
(DFunDef false "wasmDemandOf" ((PVar "externFacts") (PVar "jsBinds") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "start") (ERecordCreate "DemandAcc" ((fa "seenUses" (EListLit)) (fa "seenKeys" (EVar "omEmpty")) (fa "seenJs" (EVar "omEmpty")) (fa "seenRefBox" (EVar "False")) (fa "seenDivGuard" (EVar "False")) (fa "seenArities" (EListLit))))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))))) (EVar "groups"))) (DoLet false false (PVar "sc") (ERecordCreate "DemandScope" ((fa "locals" (EVar "omEmpty")) (fa "topFns" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b"))))) (EVar "tops")))) (EVar "omEmpty"))) (fa "topVals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "tops")))) (EVar "omEmpty"))) (fa "jsBinds" (EVar "jsBinds")) (fa "externFacts" (EVar "externFacts"))))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dImpl") (EVar "sc"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dBind") (EVar "sc"))) (EVar "start")) (EVar "groups"))) (EVar "impls"))) (DoExpr (ETuple (ERecordCreate "WasmDemand" ((fa "uses" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenUses"))) (fa "refBox" (EFieldAccess (EVar "acc") "seenRefBox")) (fa "divGuard" (EFieldAccess (EVar "acc") "seenDivGuard")) (fa "tupleArities" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenArities"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenKeys")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "seenJs")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenJs")))))))
(DTypeSig false "noteUse" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "WasmUse") (TyCon "DemandAcc"))))
(DFunDef false "noteUse" ((PVar "acc") (PVar "u")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "acc") "seenUses")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenUses" (EBinOp "::" (EVar "u") (EFieldAccess (EVar "acc") "seenUses")))))))
(DTypeSig false "noteKey" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteKey" ((PVar "acc") (PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "acc") "seenKeys")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenKeys" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EFieldAccess (EVar "acc") "seenKeys")))))))
(DTypeSig false "noteArity" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Int") (TyCon "DemandAcc"))))
(DFunDef false "noteArity" ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "acc") "seenArities")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenArities" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "acc") "seenArities")))))))
(DTypeSig false "noteRefBox" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteRefBox" ((PVar "acc")) (EIf (EFieldAccess (EVar "acc") "seenRefBox") (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenRefBox" (EVar "True"))))))
(DTypeSig false "isHostBoundHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHostBoundHead" ((PVar "name")) (EBinOp "&&" (EApp (EVar "isRuntimeBoundHead") (EVar "name")) (EBinOp "/=" (EVar "name") (ELit (LString "$withExecBound")))))
(DTypeSig false "noteName" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteName" ((PVar "acc") (PVar "name")) (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "acc") (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmRefCell")) () (EApp (EVar "noteRefBox") (EVar "acc"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "noteArity")) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EApp (EVar "fold") (EVar "noteUse")) (EVar "acc")) (EApp (EVar "wasmUses") (EVar "name")))) (EApp (EVar "wasmHostKeys") (EVar "name")))) (EApp (EVar "wasmTupleArities") (EVar "name"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noteExtern" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "noteExtern" ((PVar "sc") (PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "sc") "jsBinds")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "sc") "externFacts")) (EVar "name")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "noteName") (EVar "acc")) (EVar "key"))) (arm (PCon "None") () (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EVar "acc"))))) (arm (PCon "Some" (PTuple (PVar "js") (PTuple (PVar "params") (PVar "result")))) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "acc") "seenJs")) (EVar "acc") (EBlock (DoLet false false (PVar "imp") (ERecordCreate "JsImport" ((fa "medakaName" (EVar "name")) (fa "jsName" (EVar "js")) (fa "params" (EVar "params")) (fa "result" (EVar "result"))))) (DoExpr (EApp (EApp (EVar "noteJsResult") (EApp (EApp (EApp (EVar "fold") (EVar "noteJsParam")) (ERecordUpdate (EVar "acc") ((fa "seenJs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "imp")) (EFieldAccess (EVar "acc") "seenJs")))))) (EVar "params"))) (EVar "result"))))))))
(DTypeSig false "noteJsParam" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsPathKeys")))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "Array"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EBinOp "++" (EVar "jsPathKeys") (EVar "jsResultKeys"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsResult" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsResult" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsResultKeys")))
(DFunDef false "noteJsResult" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsBoxed" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "Float"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "jsPathKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsPathKeys" () (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push"))))
(DTypeSig false "jsResultKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsResultKeys" () (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word"))))
(DTypeSig false "noteFileBound" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteFileBound" ((PVar "acc")) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "UseList"))) (EVar "fileBoundHostKeys")))
(DTypeSig false "noteTag" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteTag" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "noteBinop" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "++"))) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStrLeaf"))) (EVar "UseStr"))) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "::"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "/"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "%"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "bindIn" (TyFun (TyCon "DemandScope") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "DemandScope"))))
(DFunDef false "bindIn" ((PVar "sc") (PVar "pats")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "CW.patBinders")) (EVar "pats")) (arm (PList) () (EVar "sc")) (arm (PVar "names") () (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EVar "names")) (EFieldAccess (EVar "sc") "locals"))))))))
(DTypeSig false "isLocal" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLocal" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "locals")))
(DTypeSig false "isCoreFn" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCoreFn" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x"))) (EFieldAccess (EVar "sc") "topFns")))
(DTypeSig false "dVar" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "dVar" ((PVar "sc") (PVar "acc") (PVar "x")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topVals"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "x"))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "x"))))
(DTypeSig false "dBind" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CBind") (TyCon "DemandAcc")))))
(DFunDef false "dBind" ((PVar "sc") (PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dClause") (EVar "sc"))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "dClause" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CClause") (TyCon "DemandAcc")))))
(DFunDef false "dClause" ((PVar "sc") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "dImpl" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CImplEntry") (TyCon "DemandAcc")))))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DTypeSig false "dExpr" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "es")))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dField") (EVar "sc"))) (EVar "acc")) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "ex")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EApp (EVar "dAppHead") (EVar "sc")) (EVar "acc")) (EVar "hd"))) (EVar "args")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "dVar") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LFloat" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LU64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LI64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LString" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LChar" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EVar "acc")) (EVar "b")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteBinop") (EApp (EApp (EVar "noteTag") (EVar "acc")) (EVar "tag"))) (EVar "op"))) (EVar "l"))) (EVar "r")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "f")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "a"))) (EVar "b")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EVar "acc")) (EVar "stmts")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (EFieldAccess (EVar "sc") "locals")))))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dBind") (EVar "inner"))) (EVar "acc")) (EVar "binds"))) (EVar "b")))))
(DFunDef false "dExpr" (PWild (PVar "acc") (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc"))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dAppHead" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "f") PWild)) (EIf (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "f")))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "f"))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PVar "h")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "h")))
(DTypeSig false "dField" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CField") (TyCon "DemandAcc")))))
(DFunDef false "dField" ((PVar "sc") (PVar "acc") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dArm" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CArm") (TyCon "DemandAcc")))))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")) (EVar "body")))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")))
(DTypeSig false "dGuards" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "DemandAcc")))))
(DFunDef false "dGuards" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dGuarded" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyCon "DemandAcc"))))))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PList) (PVar "body")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")) (EVar "body")))
(DTypeSig false "dStmts" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "DemandAcc")))))
(DFunDef false "dStmts" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dStmts") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "e"))) (EVar "rest")))))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dPat" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Pat") (TyCon "DemandAcc"))))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "h"))) (EVar "t")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "args")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p")))
(DFunDef false "dPat" ((PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "dTree" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTree") (TyCon "DemandAcc"))))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTGuard" PWild (PVar "fail"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EVar "fail")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EVar "sub")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EVar "fold") (EVar "dBranch")) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "dTree" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "dBranch" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTBranch") (TyCon "DemandAcc"))))
(DFunDef false "dBranch" ((PVar "acc") (PCon "CTBranch" (PVar "h") (PVar "sub"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EVar "dSwitchHead") (EVar "acc")) (EVar "h"))) (EVar "sub")))
(DTypeSig false "dSwitchHead" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CHead") (TyCon "DemandAcc"))))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HCons")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HNil")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HTuple" (PVar "n"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EVar "n")))
(DFunDef false "dSwitchHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig true "hasUse" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "WasmUse") (TyCon "Bool"))))
(DFunDef false "hasUse" ((PVar "demand") (PVar "u")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "demand") "uses")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CStmt" true) (mem "CArm" true) (mem "CHead" true) (mem "CTree" true) (mem "CTBranch" true) (mem "isRuntimeBoundHead" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "WasmFamily" true) (mem "wasmUses" false) (mem "wasmHostKeys" false) (mem "wasmTupleArities" false) (mem "wasmFamily" false) (mem "fileBoundHostKeys" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false) (mem "flattenApp" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true))))
(DData Public "WasmDemand" () ((variant "WasmDemand" (ConNamed (field "uses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "refBox" (TyCon "Bool")) (field "divGuard" (TyCon "Bool")) (field "tupleArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "WasmDemand")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) (PRec "WasmDemand" ((rf "uses" (PVar "$der$b0")) (rf "refBox" (PVar "$der$b1")) (rf "divGuard" (PVar "$der$b2")) (rf "tupleArities" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "WasmDemand")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WasmDemand {")) (ELit (LString " uses = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", refBox = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", divGuard = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tupleArities = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Private "DemandAcc" () ((variant "DemandAcc" (ConNamed (field "seenUses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "seenKeys" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "seenJs" (TyApp (TyCon "OrdMap") (TyCon "JsImport"))) (field "seenRefBox" (TyCon "Bool")) (field "seenDivGuard" (TyCon "Bool")) (field "seenArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Private "DemandScope" () ((variant "DemandScope" (ConNamed (field "locals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topVals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "jsBinds" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")))))) ())
(DTypeSig true "wasmDemandOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyTuple (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "JsImport"))))))))
(DFunDef false "wasmDemandOf" ((PVar "externFacts") (PVar "jsBinds") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "start") (ERecordCreate "DemandAcc" ((fa "seenUses" (EListLit)) (fa "seenKeys" (EVar "omEmpty")) (fa "seenJs" (EVar "omEmpty")) (fa "seenRefBox" (EVar "False")) (fa "seenDivGuard" (EVar "False")) (fa "seenArities" (EListLit))))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))))) (EVar "groups"))) (DoLet false false (PVar "sc") (ERecordCreate "DemandScope" ((fa "locals" (EVar "omEmpty")) (fa "topFns" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b"))))) (EVar "tops")))) (EVar "omEmpty"))) (fa "topVals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "tops")))) (EVar "omEmpty"))) (fa "jsBinds" (EVar "jsBinds")) (fa "externFacts" (EVar "externFacts"))))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dImpl") (EVar "sc"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dBind") (EVar "sc"))) (EVar "start")) (EVar "groups"))) (EVar "impls"))) (DoExpr (ETuple (ERecordCreate "WasmDemand" ((fa "uses" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenUses"))) (fa "refBox" (EFieldAccess (EVar "acc") "seenRefBox")) (fa "divGuard" (EFieldAccess (EVar "acc") "seenDivGuard")) (fa "tupleArities" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenArities"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenKeys")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "seenJs")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenJs")))))))
(DTypeSig false "noteUse" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "WasmUse") (TyCon "DemandAcc"))))
(DFunDef false "noteUse" ((PVar "acc") (PVar "u")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "acc") "seenUses")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenUses" (EBinOp "::" (EVar "u") (EFieldAccess (EVar "acc") "seenUses")))))))
(DTypeSig false "noteKey" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteKey" ((PVar "acc") (PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "acc") "seenKeys")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenKeys" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EFieldAccess (EVar "acc") "seenKeys")))))))
(DTypeSig false "noteArity" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Int") (TyCon "DemandAcc"))))
(DFunDef false "noteArity" ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "acc") "seenArities")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenArities" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "acc") "seenArities")))))))
(DTypeSig false "noteRefBox" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteRefBox" ((PVar "acc")) (EIf (EFieldAccess (EVar "acc") "seenRefBox") (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenRefBox" (EVar "True"))))))
(DTypeSig false "isHostBoundHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHostBoundHead" ((PVar "name")) (EBinOp "&&" (EApp (EVar "isRuntimeBoundHead") (EVar "name")) (EBinOp "/=" (EVar "name") (ELit (LString "$withExecBound")))))
(DTypeSig false "noteName" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteName" ((PVar "acc") (PVar "name")) (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "acc") (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmRefCell")) () (EApp (EVar "noteRefBox") (EVar "acc"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteArity")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteUse")) (EVar "acc")) (EApp (EVar "wasmUses") (EVar "name")))) (EApp (EVar "wasmHostKeys") (EVar "name")))) (EApp (EVar "wasmTupleArities") (EVar "name"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noteExtern" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "noteExtern" ((PVar "sc") (PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "sc") "jsBinds")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "sc") "externFacts")) (EVar "name")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "noteName") (EVar "acc")) (EVar "key"))) (arm (PCon "None") () (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EVar "acc"))))) (arm (PCon "Some" (PTuple (PVar "js") (PTuple (PVar "params") (PVar "result")))) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "acc") "seenJs")) (EVar "acc") (EBlock (DoLet false false (PVar "imp") (ERecordCreate "JsImport" ((fa "medakaName" (EVar "name")) (fa "jsName" (EVar "js")) (fa "params" (EVar "params")) (fa "result" (EVar "result"))))) (DoExpr (EApp (EApp (EVar "noteJsResult") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteJsParam")) (ERecordUpdate (EVar "acc") ((fa "seenJs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "imp")) (EFieldAccess (EVar "acc") "seenJs")))))) (EVar "params"))) (EVar "result"))))))))
(DTypeSig false "noteJsParam" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsPathKeys")))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "Array"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EBinOp "++" (EVar "jsPathKeys") (EVar "jsResultKeys"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsResult" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsResult" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsResultKeys")))
(DFunDef false "noteJsResult" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsBoxed" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "Float"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "jsPathKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsPathKeys" () (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push"))))
(DTypeSig false "jsResultKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsResultKeys" () (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word"))))
(DTypeSig false "noteFileBound" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteFileBound" ((PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "UseList"))) (EVar "fileBoundHostKeys")))
(DTypeSig false "noteTag" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteTag" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "noteBinop" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "++"))) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStrLeaf"))) (EVar "UseStr"))) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "::"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "/"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "%"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "bindIn" (TyFun (TyCon "DemandScope") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "DemandScope"))))
(DFunDef false "bindIn" ((PVar "sc") (PVar "pats")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "CW.patBinders")) (EVar "pats")) (arm (PList) () (EVar "sc")) (arm (PVar "names") () (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EVar "names")) (EFieldAccess (EVar "sc") "locals"))))))))
(DTypeSig false "isLocal" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLocal" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "locals")))
(DTypeSig false "isCoreFn" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCoreFn" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x"))) (EFieldAccess (EVar "sc") "topFns")))
(DTypeSig false "dVar" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "dVar" ((PVar "sc") (PVar "acc") (PVar "x")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topVals"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "x"))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "x"))))
(DTypeSig false "dBind" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CBind") (TyCon "DemandAcc")))))
(DFunDef false "dBind" ((PVar "sc") (PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dClause") (EVar "sc"))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "dClause" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CClause") (TyCon "DemandAcc")))))
(DFunDef false "dClause" ((PVar "sc") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "dImpl" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CImplEntry") (TyCon "DemandAcc")))))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DTypeSig false "dExpr" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "es")))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dField") (EVar "sc"))) (EVar "acc")) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "ex")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EApp (EVar "dAppHead") (EVar "sc")) (EVar "acc")) (EVar "hd"))) (EVar "args")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "dVar") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LFloat" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LU64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LI64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LString" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LChar" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EVar "acc")) (EVar "b")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteBinop") (EApp (EApp (EVar "noteTag") (EVar "acc")) (EVar "tag"))) (EVar "op"))) (EVar "l"))) (EVar "r")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "f")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "a"))) (EVar "b")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EVar "acc")) (EVar "stmts")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (EFieldAccess (EVar "sc") "locals")))))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dBind") (EVar "inner"))) (EVar "acc")) (EVar "binds"))) (EVar "b")))))
(DFunDef false "dExpr" (PWild (PVar "acc") (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc"))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dAppHead" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "f") PWild)) (EIf (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "f")))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "f"))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PVar "h")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "h")))
(DTypeSig false "dField" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CField") (TyCon "DemandAcc")))))
(DFunDef false "dField" ((PVar "sc") (PVar "acc") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dArm" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CArm") (TyCon "DemandAcc")))))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")) (EVar "body")))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")))
(DTypeSig false "dGuards" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "DemandAcc")))))
(DFunDef false "dGuards" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dGuarded" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyCon "DemandAcc"))))))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PList) (PVar "body")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")) (EVar "body")))
(DTypeSig false "dStmts" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "DemandAcc")))))
(DFunDef false "dStmts" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dStmts") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "e"))) (EVar "rest")))))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dPat" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Pat") (TyCon "DemandAcc"))))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "h"))) (EVar "t")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "args")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p")))
(DFunDef false "dPat" ((PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "dTree" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTree") (TyCon "DemandAcc"))))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTGuard" PWild (PVar "fail"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EVar "fail")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EMethodRef "sub")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EMethodRef "fold") (EVar "dBranch")) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "dTree" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "dBranch" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTBranch") (TyCon "DemandAcc"))))
(DFunDef false "dBranch" ((PVar "acc") (PCon "CTBranch" (PVar "h") (PVar "sub"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EVar "dSwitchHead") (EVar "acc")) (EVar "h"))) (EMethodRef "sub")))
(DTypeSig false "dSwitchHead" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CHead") (TyCon "DemandAcc"))))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HCons")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HNil")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HTuple" (PVar "n"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EVar "n")))
(DFunDef false "dSwitchHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig true "hasUse" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "WasmUse") (TyCon "Bool"))))
(DFunDef false "hasUse" ((PVar "demand") (PVar "u")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "demand") "uses")))
