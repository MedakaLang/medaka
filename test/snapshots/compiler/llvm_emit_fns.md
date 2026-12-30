# META
source_lines=312
stages=DESUGAR,MARK
# SOURCE
-- Top-level function definitions, with their clauses and their raw workers.

import backend.llvm_emit_boxes.{unboxFloat, rawOfWord, wordOfRaw, openBoxSlot}
import backend.llvm_emit_calls.{directCallWith}
import backend.llvm_emit_expr.{emitFnBody, emitTailClauseTree}
import backend.llvm_emit_params.{
  implParamDecls, argParam, clauseParamName, implParamEnvTyped, paramDecls,
  paramEnv
}
import backend.llvm_emit_shapes.{
  clauseArity, allClausesPVar, clausePairs, allPVar
}
import backend.llvm_emit_sigs.{sigLookup}
import backend.llvm_emit_sites.{siteFtBody}
import backend.llvm_emit_state.{gapU, TailDefine(..), Emit, hiddenBind}
import backend.llvm_emit_text.{
  fnAttrs, setScopeOfBind, freshReg, beginDefine, emit, DefineSite(..),
  defineHeader, setSymOrigin, closeDefine, emitAsDeclares
}
import backend.llvm_emit_trmc.{emitTrmcFn, emitGDispFor}
import backend.llvm_emit_types.{
  LTy(..), FnSig(..), RawKind(..), RawWorker(..), rawKindTy, isRawF64,
  sameRawKind
}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..), excuseSymbol
}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.trmc_analysis.{dispGroupOf}
import backend.trmc_analysis.{isTrmcFn}
import frontend.ast.{Lit(..), Pat(..), Addr(..), Loc}
import ir.core_ir.{CExpr(..), CBind(..), CClause(..), CStmt(..)}
import ir.core_walk.{patBinders}
import list.{mapWithIndex, zip}
import support.ordmap.{OrdMap, omInsert, omLookup, omEmpty}
import support.region.{RegionSite(..), withRegion}
import support.util.{listLen}

-- Each top-level binding with parameters becomes a define of its own, with a raw
-- worker beside it when it has one (`rawWorkerOf`).
export
emitFns : Emit -> List CBind -> Unit
emitFns _ [] = ()
emitFns e ((b@(CBind name _ site _)) :: rest) =
  setScopeOfBind e name
  setSymOrigin e name site
  -- PROGRAM half (issue #118): a prelude bind's define already lives in prelude.o,
  -- so emit it, keep the side effects, and ship only its `declare`.
  let emitOne _ =
    if hiddenBind e name then emitAsDeclares e (_ => emitFn e b) else emitFn e b
  withRegion EmitFunction emitOne
  emitFns e rest

-- (b′) routing first (mirrors wasm's emitRefFnBind precedence: a multi-member
-- group claims its members ahead of Stage-1 TRMC; the shared detection's v5 keeps
-- Stage-1-claimable SINGLETONS out of groups).  A group MEMBER's body lives as
-- basic blocks inside the root's group define; the ROOT emits the whole group
-- define at its own bind position (deterministic emission order), and an ENTRY
-- member (one referenced outside the group) emits a copy of it entered at itself.
-- Any other member emits nothing standalone (v3 proves nothing references it).
export
emitFn : Emit -> CBind -> Unit
emitFn e (CBind name [CClause pats body] site _) =
  match dispGroupOf !e.gDispGroups name
    Some grp => emitGDispFor e grp name
    None => match omLookup name !e.rawWorkers
      Some w => emitRawWorkerFn e name [(pats, body)] site w
      None => emitFnSingle e name pats (siteFtBody e site body) site

emitFn e (CBind name (c :: rest) site _) = match dispGroupOf !e.gDispGroups name
  Some grp => emitGDispFor e grp name
  None =>
    let clauses = clausePairs (c :: rest)
    match omLookup name !e.rawWorkers
      Some w => emitRawWorkerFn e name clauses site w
      None =>
        if not (trmcTryFn e name clauses False site) then
          emitMultiClauseFn e name clauses site
emitFn e (CBind name [] _ _) =
  -- in record mode the gap stands in for this function's define
  let sym = Generated (LN.llvmName (LN.LUserFunction name))
  e.symbols := excuseSymbol sym !e.symbols
  e.excusedCalls := sym :: !e.excusedCalls
  gapU e "top-level function with no clauses"

-- a single-clause function with no raw worker.
emitFnSingle : Emit -> String -> List Pat -> CExpr -> Loc -> Unit
emitFnSingle e name pats body site =
  if trmcTryFn e name [(pats, body)] True site then
    ()
  else if allPVar pats then
    emitFnClause e name pats body
  else
    emitMultiClauseFn e name [(pats, body)] site

-- TRMC branch point (TRMC-DESIGN.md §"Emitter touchpoints" #2): if the plan's
-- verdict (`EmitPlan.trmc`) holds `name` — its clauses are TRMC-eligible AND its
-- leading-dict count is uniform across clauses (a dict-carrying define, i.e. every unannotated
-- polymorphic builder, is admitted; the dict is just another loop slot, and
-- the signature is read off the LOWERED clauses so `ptys` is already
-- dict-inclusive),
-- emit it as a destination-passing loop and return True; else
-- return False so the caller falls back to the current (stack-growing) codegen.
-- `forceSingle` marks the all-PVar single-clause path so emitTrmcFn descends the
-- CIf-guarded body directly instead of the decision-tree chain.
trmcTryFn : Emit -> String -> List (List Pat, CExpr) -> Bool -> Loc -> Bool
trmcTryFn e name clauses forceSingle site =
  let arity = clauseArity clauses
  let single = forceSingle && allClausesPVar clauses
  if isTrmcFn e.trmc name then
    let ptys = match sigLookup e name
      Some (FnSig ts _) => ts
      None => []
    let (spats, sbody) = match clauses
      (ps, b) :: _ => (ps, b)
      [] => ([], CLit LUnit)
    emitTrmcFn e name arity ptys clauses single spats sbody site
    True
  else
    False

-- A function of several clauses, or with a parameter that is not a variable: a
-- decision tree over its parameters (`emitClauseTree`), typed from its signature.
emitMultiClauseFn : Emit -> String -> List (List Pat, CExpr) -> Loc -> Unit
emitMultiClauseFn e name clauses site =
  let arity = clauseArity clauses
  let ptys = match sigLookup e name
    Some (FnSig ts _) => ts
    None => []
  let env = implParamEnvTyped arity ptys 0
  let _ = beginDefine e
  defineHeader
    e
    TopLevelDefine
    (LN.llvmName (LN.LUserFunction name))
    (FuncProto TailCC "i64" (implParamDecls arity 0) (fnAttrs e name))
  emit e "entry:"
  emitTailClauseTree
    e
    env
    (TailDefine (LN.llvmName (LN.LUserFunction name)) arity False RawWord)
    arity
    clauses
    site
  closeDefine e
  emit e ""

-- The worker `@mdk.worker.raw.<name>` and the uniform-ABI wrapper
-- `@mdk.user.<name>`.
emitRawWorkerFn : Emit ->
  String ->
  List (List Pat, CExpr) ->
  Loc ->
  RawWorker ->
  Unit
emitRawWorkerFn e name clauses site (RawWorker arity ks rk) =
  let ptys = match sigLookup e name
    Some (FnSig ts _) => ts
    None => []
  let worker = LN.llvmName (LN.LRawWorker name)
  let rty = rawKindTy rk
  let _ = beginDefine e
  defineHeader
    e
    TopLevelDefine
    worker
    (FuncProto
      TailCC
      rty
      (rawParamDecls ks 0)
      (fnAttrs e name ++ workerAttrs (rk :: ks)))
  emit e "entry:"
  let self = TailDefine worker arity False rk
  match clauses
    [(pats, body)] if allPVar pats =>
      emitFnBody
        e
        (rawParamEnv e (flatMap patBinders pats) ptys ks 0)
        self
        (siteFtBody e site body)
    _ =>
      emitTailClauseTree
        e
        (rawParamEnv e (map clauseParamName [0..arity]) ptys ks 0)
        self
        arity
        (map (rawClause ks) clauses)
        site
  closeDefine e
  emit e ""
  let _ = beginDefine e
  defineHeader
    e
    TopLevelDefine
    (LN.llvmName (LN.LUserFunction name))
    (FuncProto TailCC "i64" (map argParam [0..arity]) (fnAttrs e name))
  emit e "entry:"
  let ops = rawWrapperArgs e ks 0
  let r = freshReg e
  let modifier = if sameRawKind rk RawWord then TailCall else NoTailCall
  let call = directCallWith e modifier (Generated worker) rty ops
  emit e "  \{r} = \{call}"
  emit e "  ret i64 \{wordOfRaw e rk r}"
  closeDefine e
  emit e ""

-- Inlining a worker that takes or returns a `double` also saves moving it between
-- register files, which LLVM's cost of a call leaves out: twice its default bound.
workerAttrs : List RawKind -> String
workerAttrs ks =
  if any isRawF64 ks then " \"function-inline-threshold\"=\"450\"" else ""

-- A clause whose Float positions of a worker are `double`s: its patterns there,
-- each a variable or `_`, leave the matrix, whose columns are words, and a `let`
-- gives the variable the parameter's name.
rawClause : List RawKind -> (List Pat, CExpr) -> (List Pat, CExpr)
rawClause ks (pats, body) =
  let named =
    filterMap
      identity
      (mapWithIndex
        (i (p, k) => match p
          PVar _ _ _ if isRawF64 k =>
            Some (CSLet False p (CVar (clauseParamName i) AGlobal))
          _ => None)
        (zip pats ks))
  let kept = map ((p, k) => if isRawF64 k then PWild else p) (zip pats ks)
  match named
    [] => (kept, body)
    _ => (kept, CBlock (named ++ [CSExpr body]))

-- the worker's parameter list.
rawParamDecls : List RawKind -> Int -> List LlvmParam
rawParamDecls [] _ = []
rawParamDecls (k :: rest) i =
  let arg = "%arg" ++ intToString i
  match k
    RawF64B =>
      LlvmParam "double" arg
        :: LlvmParam "i64" (arg ++ "w")
        :: rawParamDecls rest (i + 1)
    _ => LlvmParam (rawKindTy k) arg :: rawParamDecls rest (i + 1)

-- the wrapper's worker arguments: each parameter's word unboxed or untagged to
-- its position's kind.
rawWrapperArgs : Emit -> List RawKind -> Int -> List (String, String)
rawWrapperArgs _ [] _ = []
rawWrapperArgs e (k :: rest) i =
  let a = "%arg" ++ intToString i
  match k
    RawF64B =>
      let d = unboxFloat e a
      ("double", d) :: ("i64", a) :: rawWrapperArgs e rest (i + 1)
    _ =>
      let op = rawOfWord e k a
      (rawKindTy k, op) :: rawWrapperArgs e rest (i + 1)

-- The worker's env, each parameter under its name: a raw one holds its payload
-- (LTU64U), its `i32` (LTU32U, LTI32U) or its `double` (LTFloatU, LTFloatS with
-- the box it came with in its slot), the others their words at the signature's
-- types.
rawParamEnv : Emit ->
  List String ->
  List LTy ->
  List RawKind ->
  Int ->
  OrdMap (String, LTy)
rawParamEnv e (x :: rest) tys (k :: ks) i =
  let arg = "%arg" ++ intToString i
  let (ty, tys2) = match tys
    t :: ts => (t, ts)
    [] => (LTInt, [])
  let lty = match k
    RawU64 => LTU64U
    RawU32 => LTU32U
    RawI32 => LTI32U
    RawF64 => LTFloatU
    RawF64B => openBoxSlot e arg (arg ++ "w")
    RawWord => ty
  omInsert x (arg, lty) (rawParamEnv e rest tys2 ks (i + 1))
rawParamEnv _ _ _ _ _ = omEmpty

emitFnClause : Emit -> String -> List Pat -> CExpr -> Unit
emitFnClause e name pats body =
  let ptys = match sigLookup e name
    Some (FnSig ts _) => ts
    None => allInt pats
  let env = paramEnv pats ptys 0
  let _ = beginDefine e
  defineHeader
    e
    TopLevelDefine
    (LN.llvmName (LN.LUserFunction name))
    (FuncProto TailCC "i64" (paramDecls pats 0) (fnAttrs e name))
  emit e "entry:"
  emitFnBody
    e
    env
    (TailDefine
      (LN.llvmName (LN.LUserFunction name))
      (listLen pats)
      False
      RawWord)
    body
  closeDefine e
  emit e ""

-- default param types when no signature was inferred (every param Int).
allInt : List Pat -> List LTy
allInt [] = []
allInt (_ :: rest) = LTInt :: allInt rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "unboxFloat" false) (mem "rawOfWord" false) (mem "wordOfRaw" false) (mem "openBoxSlot" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCallWith" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitFnBody" false) (mem "emitTailClauseTree" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "argParam" false) (mem "clauseParamName" false) (mem "implParamEnvTyped" false) (mem "paramDecls" false) (mem "paramEnv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "clauseArity" false) (mem "allClausesPVar" false) (mem "clausePairs" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteFtBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "TailDefine" true) (mem "Emit" false) (mem "hiddenBind" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "fnAttrs" false) (mem "setScopeOfBind" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "setSymOrigin" false) (mem "closeDefine" false) (mem "emitAsDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_trmc") ((mem "emitTrmcFn" false) (mem "emitGDispFor" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindTy" false) (mem "isRawF64" false) (mem "sameRawKind" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "excuseSymbol" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "dispGroupOf" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "isTrmcFn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Addr" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig true "emitFns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitFns" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitFns" ((PVar "e") (PCons (PAs "b" (PCon "CBind" (PVar "name") PWild (PVar "site") PWild)) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false true (PVar "emitOne") (ELam (PWild) (EIf (EApp (EApp (EVar "hiddenBind") (EVar "e")) (EVar "name")) (EApp (EApp (EVar "emitAsDeclares") (EVar "e")) (ELam (PWild) (EApp (EApp (EVar "emitFn") (EVar "e")) (EVar "b")))) (EApp (EApp (EVar "emitFn") (EVar "e")) (EVar "b"))))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "EmitFunction")) (EVar "emitOne"))) (DoExpr (EApp (EApp (EVar "emitFns") (EVar "e")) (EVar "rest")))))
(DTypeSig true "emitFn" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyCon "Unit"))))
(DFunDef false "emitFn" ((PVar "e") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "site") PWild)) (EMatch (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")) (arm (PCon "Some" (PVar "grp")) () (EApp (EApp (EApp (EVar "emitGDispFor") (EVar "e")) (EVar "grp")) (EVar "name"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerFn") (EVar "e")) (EVar "name")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "site")) (EVar "w"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitFnSingle") (EVar "e")) (EVar "name")) (EVar "pats")) (EApp (EApp (EApp (EVar "siteFtBody") (EVar "e")) (EVar "site")) (EVar "body"))) (EVar "site")))))))
(DFunDef false "emitFn" ((PVar "e") (PCon "CBind" (PVar "name") (PCons (PVar "c") (PVar "rest")) (PVar "site") PWild)) (EMatch (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")) (arm (PCon "Some" (PVar "grp")) () (EApp (EApp (EApp (EVar "emitGDispFor") (EVar "e")) (EVar "grp")) (EVar "name"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "clauses") (EApp (EVar "clausePairs") (EBinOp "::" (EVar "c") (EVar "rest")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerFn") (EVar "e")) (EVar "name")) (EVar "clauses")) (EVar "site")) (EVar "w"))) (arm (PCon "None") () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "trmcTryFn") (EVar "e")) (EVar "name")) (EVar "clauses")) (EVar "False")) (EVar "site"))) (EApp (EApp (EApp (EApp (EVar "emitMultiClauseFn") (EVar "e")) (EVar "name")) (EVar "clauses")) (EVar "site")) (ELit LUnit)))))))))
(DFunDef false "emitFn" ((PVar "e") (PCon "CBind" (PVar "name") (PList) PWild PWild)) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symbols")) (EApp (EApp (EVar "excuseSymbol") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "excusedCalls")) (EBinOp "::" (EVar "sym") (EUnOp "!" (EFieldAccess (EVar "e") "excusedCalls"))))) (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "top-level function with no clauses"))))))
(DTypeSig false "emitFnSingle" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))
(DFunDef false "emitFnSingle" ((PVar "e") (PVar "name") (PVar "pats") (PVar "body") (PVar "site")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "trmcTryFn") (EVar "e")) (EVar "name")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "True")) (EVar "site")) (ELit LUnit) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "emitFnClause") (EVar "e")) (EVar "name")) (EVar "pats")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "emitMultiClauseFn") (EVar "e")) (EVar "name")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "site")))))
(DTypeSig false "trmcTryFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyCon "Bool")))))))
(DFunDef false "trmcTryFn" ((PVar "e") (PVar "name") (PVar "clauses") (PVar "forceSingle") (PVar "site")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EVar "clauses"))) (DoLet false false (PVar "single") (EBinOp "&&" (EVar "forceSingle") (EApp (EVar "allClausesPVar") (EVar "clauses")))) (DoExpr (EIf (EApp (EApp (EVar "isTrmcFn") (EFieldAccess (EVar "e") "trmc")) (EVar "name")) (EBlock (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PTuple (PVar "spats") (PVar "sbody")) (EMatch (EVar "clauses") (arm (PCons (PTuple (PVar "ps") (PVar "b")) PWild) () (ETuple (EVar "ps") (EVar "b"))) (arm (PList) () (ETuple (EListLit) (EApp (EVar "CLit") (EVar "LUnit")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcFn") (EVar "e")) (EVar "name")) (EVar "arity")) (EVar "ptys")) (EVar "clauses")) (EVar "single")) (EVar "spats")) (EVar "sbody")) (EVar "site"))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "emitMultiClauseFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "emitMultiClauseFn" ((PVar "e") (PVar "name") (PVar "clauses") (PVar "site")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EVar "clauses"))) (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "implParamEnvTyped") (EVar "arity")) (EVar "ptys")) (ELit (LInt 0)))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "arity")) (EVar "clauses")) (EVar "site"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "emitRawWorkerFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Loc") (TyFun (TyCon "RawWorker") (TyCon "Unit")))))))
(DFunDef false "emitRawWorkerFn" ((PVar "e") (PVar "name") (PVar "clauses") (PVar "site") (PCon "RawWorker" (PVar "arity") (PVar "ks") (PVar "rk"))) (EBlock (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "worker") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LRawWorker") (EVar "name")))) (DoLet false false (PVar "rty") (EApp (EVar "rawKindTy") (EVar "rk"))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "worker")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (EVar "rty")) (EApp (EApp (EVar "rawParamDecls") (EVar "ks")) (ELit (LInt 0)))) (EBinOp "++" (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name")) (EApp (EVar "workerAttrs") (EBinOp "::" (EVar "rk") (EVar "ks"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "self") (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "worker")) (EVar "arity")) (EVar "False")) (EVar "rk"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PTuple (PVar "pats") (PVar "body"))) ((GBool (EApp (EVar "allPVar") (EVar "pats")))) (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rawParamEnv") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "ptys")) (EVar "ks")) (ELit (LInt 0)))) (EVar "self")) (EApp (EApp (EApp (EVar "siteFtBody") (EVar "e")) (EVar "site")) (EVar "body")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rawParamEnv") (EVar "e")) (EApp (EApp (EVar "map") (EVar "clauseParamName")) (ERangeList (ELit (LInt 0)) (EVar "arity") false))) (EVar "ptys")) (EVar "ks")) (ELit (LInt 0)))) (EVar "self")) (EVar "arity")) (EApp (EApp (EVar "map") (EApp (EVar "rawClause") (EVar "ks"))) (EVar "clauses"))) (EVar "site"))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "map") (EVar "argParam")) (ERangeList (ELit (LInt 0)) (EVar "arity") false))) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "rawWrapperArgs") (EVar "e")) (EVar "ks")) (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "modifier") (EIf (EApp (EApp (EVar "sameRawKind") (EVar "rk")) (EVar "RawWord")) (EVar "TailCall") (EVar "NoTailCall"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "modifier")) (EApp (EVar "Generated") (EVar "worker"))) (EVar "rty")) (EVar "ops"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "wordOfRaw") (EVar "e")) (EVar "rk")) (EVar "r")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "workerAttrs" (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyCon "String")))
(DFunDef false "workerAttrs" ((PVar "ks")) (EIf (EApp (EApp (EVar "any") (EVar "isRawF64")) (EVar "ks")) (ELit (LString " \"function-inline-threshold\"=\"450\"")) (ELit (LString ""))))
(DTypeSig false "rawClause" (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "rawClause" ((PVar "ks") (PTuple (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filterMap") (EVar "identity")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PTuple (PVar "p") (PVar "k"))) (EMatch (EVar "p") (arm (PCon "PVar" PWild PWild PWild) ((GBool (EApp (EVar "isRawF64") (EVar "k")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "p")) (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "AGlobal"))))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "zip") (EVar "pats")) (EVar "ks"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "p") (PVar "k"))) (EIf (EApp (EVar "isRawF64") (EVar "k")) (EVar "PWild") (EVar "p")))) (EApp (EApp (EVar "zip") (EVar "pats")) (EVar "ks")))) (DoExpr (EMatch (EVar "named") (arm (PList) () (ETuple (EVar "kept") (EVar "body"))) (arm PWild () (ETuple (EVar "kept") (EApp (EVar "CBlock") (EBinOp "++" (EVar "named") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))))))
(DTypeSig false "rawParamDecls" (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "rawParamDecls" ((PList) PWild) (EListLit))
(DFunDef false "rawParamDecls" ((PCons (PVar "k") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "arg") (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EMatch (EVar "k") (arm (PCon "RawF64B") () (EBinOp "::" (EApp (EApp (EVar "LlvmParam") (ELit (LString "double"))) (EVar "arg")) (EBinOp "::" (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EBinOp "++" (EVar "arg") (ELit (LString "w")))) (EApp (EApp (EVar "rawParamDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (arm PWild () (EBinOp "::" (EApp (EApp (EVar "LlvmParam") (EApp (EVar "rawKindTy") (EVar "k"))) (EVar "arg")) (EApp (EApp (EVar "rawParamDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))
(DTypeSig false "rawWrapperArgs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "rawWrapperArgs" (PWild (PList) PWild) (EListLit))
(DFunDef false "rawWrapperArgs" ((PVar "e") (PCons (PVar "k") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "a") (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EMatch (EVar "k") (arm (PCon "RawF64B") () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "double")) (EVar "d")) (EBinOp "::" (ETuple (ELit (LString "i64")) (EVar "a")) (EApp (EApp (EApp (EVar "rawWrapperArgs") (EVar "e")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (arm PWild () (EBlock (DoLet false false (PVar "op") (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "rawKindTy") (EVar "k")) (EVar "op")) (EApp (EApp (EApp (EVar "rawWrapperArgs") (EVar "e")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))))
(DTypeSig false "rawParamEnv" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "rawParamEnv" ((PVar "e") (PCons (PVar "x") (PVar "rest")) (PVar "tys") (PCons (PVar "k") (PVar "ks")) (PVar "i")) (EBlock (DoLet false false (PVar "arg") (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))) (DoLet false false (PTuple (PVar "ty") (PVar "tys2")) (EMatch (EVar "tys") (arm (PCons (PVar "t") (PVar "ts")) () (ETuple (EVar "t") (EVar "ts"))) (arm (PList) () (ETuple (EVar "LTInt") (EListLit))))) (DoLet false false (PVar "lty") (EMatch (EVar "k") (arm (PCon "RawU64") () (EVar "LTU64U")) (arm (PCon "RawU32") () (EVar "LTU32U")) (arm (PCon "RawI32") () (EVar "LTI32U")) (arm (PCon "RawF64") () (EVar "LTFloatU")) (arm (PCon "RawF64B") () (EApp (EApp (EApp (EVar "openBoxSlot") (EVar "e")) (EVar "arg")) (EBinOp "++" (EVar "arg") (ELit (LString "w"))))) (arm (PCon "RawWord") () (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EVar "arg") (EVar "lty"))) (EApp (EApp (EApp (EApp (EApp (EVar "rawParamEnv") (EVar "e")) (EVar "rest")) (EVar "tys2")) (EVar "ks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DFunDef false "rawParamEnv" (PWild PWild PWild PWild PWild) (EVar "omEmpty"))
(DTypeSig false "emitFnClause" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitFnClause" ((PVar "e") (PVar "name") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EApp (EVar "allInt") (EVar "pats"))))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EVar "ptys")) (ELit (LInt 0)))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "paramDecls") (EVar "pats")) (ELit (LInt 0)))) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EVar "listLen") (EVar "pats"))) (EVar "False")) (EVar "RawWord"))) (EVar "body"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "allInt" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "LTy"))))
(DFunDef false "allInt" ((PList)) (EListLit))
(DFunDef false "allInt" ((PCons PWild (PVar "rest"))) (EBinOp "::" (EVar "LTInt") (EApp (EVar "allInt") (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "unboxFloat" false) (mem "rawOfWord" false) (mem "wordOfRaw" false) (mem "openBoxSlot" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCallWith" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitFnBody" false) (mem "emitTailClauseTree" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "argParam" false) (mem "clauseParamName" false) (mem "implParamEnvTyped" false) (mem "paramDecls" false) (mem "paramEnv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "clauseArity" false) (mem "allClausesPVar" false) (mem "clausePairs" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteFtBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "TailDefine" true) (mem "Emit" false) (mem "hiddenBind" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "fnAttrs" false) (mem "setScopeOfBind" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "setSymOrigin" false) (mem "closeDefine" false) (mem "emitAsDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_trmc") ((mem "emitTrmcFn" false) (mem "emitGDispFor" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindTy" false) (mem "isRawF64" false) (mem "sameRawKind" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "excuseSymbol" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "dispGroupOf" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "isTrmcFn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Addr" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig true "emitFns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitFns" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitFns" ((PVar "e") (PCons (PAs "b" (PCon "CBind" (PVar "name") PWild (PVar "site") PWild)) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false true (PVar "emitOne") (ELam (PWild) (EIf (EApp (EApp (EVar "hiddenBind") (EVar "e")) (EVar "name")) (EApp (EApp (EVar "emitAsDeclares") (EVar "e")) (ELam (PWild) (EApp (EApp (EVar "emitFn") (EVar "e")) (EVar "b")))) (EApp (EApp (EVar "emitFn") (EVar "e")) (EVar "b"))))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "EmitFunction")) (EVar "emitOne"))) (DoExpr (EApp (EApp (EVar "emitFns") (EVar "e")) (EVar "rest")))))
(DTypeSig true "emitFn" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyCon "Unit"))))
(DFunDef false "emitFn" ((PVar "e") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "site") PWild)) (EMatch (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")) (arm (PCon "Some" (PVar "grp")) () (EApp (EApp (EApp (EVar "emitGDispFor") (EVar "e")) (EVar "grp")) (EVar "name"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerFn") (EVar "e")) (EVar "name")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "site")) (EVar "w"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitFnSingle") (EVar "e")) (EVar "name")) (EVar "pats")) (EApp (EApp (EApp (EVar "siteFtBody") (EVar "e")) (EVar "site")) (EVar "body"))) (EVar "site")))))))
(DFunDef false "emitFn" ((PVar "e") (PCon "CBind" (PVar "name") (PCons (PVar "c") (PVar "rest")) (PVar "site") PWild)) (EMatch (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")) (arm (PCon "Some" (PVar "grp")) () (EApp (EApp (EApp (EVar "emitGDispFor") (EVar "e")) (EVar "grp")) (EVar "name"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "clauses") (EApp (EVar "clausePairs") (EBinOp "::" (EVar "c") (EVar "rest")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerFn") (EVar "e")) (EVar "name")) (EVar "clauses")) (EVar "site")) (EVar "w"))) (arm (PCon "None") () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "trmcTryFn") (EVar "e")) (EVar "name")) (EVar "clauses")) (EVar "False")) (EVar "site"))) (EApp (EApp (EApp (EApp (EVar "emitMultiClauseFn") (EVar "e")) (EVar "name")) (EVar "clauses")) (EVar "site")) (ELit LUnit)))))))))
(DFunDef false "emitFn" ((PVar "e") (PCon "CBind" (PVar "name") (PList) PWild PWild)) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symbols")) (EApp (EApp (EVar "excuseSymbol") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "excusedCalls")) (EBinOp "::" (EVar "sym") (EUnOp "!" (EFieldAccess (EVar "e") "excusedCalls"))))) (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "top-level function with no clauses"))))))
(DTypeSig false "emitFnSingle" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "Unit")))))))
(DFunDef false "emitFnSingle" ((PVar "e") (PVar "name") (PVar "pats") (PVar "body") (PVar "site")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "trmcTryFn") (EVar "e")) (EVar "name")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "True")) (EVar "site")) (ELit LUnit) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "emitFnClause") (EVar "e")) (EVar "name")) (EVar "pats")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "emitMultiClauseFn") (EVar "e")) (EVar "name")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "site")))))
(DTypeSig false "trmcTryFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyCon "Bool")))))))
(DFunDef false "trmcTryFn" ((PVar "e") (PVar "name") (PVar "clauses") (PVar "forceSingle") (PVar "site")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EVar "clauses"))) (DoLet false false (PVar "single") (EBinOp "&&" (EVar "forceSingle") (EApp (EVar "allClausesPVar") (EVar "clauses")))) (DoExpr (EIf (EApp (EApp (EVar "isTrmcFn") (EFieldAccess (EVar "e") "trmc")) (EVar "name")) (EBlock (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PTuple (PVar "spats") (PVar "sbody")) (EMatch (EVar "clauses") (arm (PCons (PTuple (PVar "ps") (PVar "b")) PWild) () (ETuple (EVar "ps") (EVar "b"))) (arm (PList) () (ETuple (EListLit) (EApp (EVar "CLit") (EVar "LUnit")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcFn") (EVar "e")) (EVar "name")) (EVar "arity")) (EVar "ptys")) (EVar "clauses")) (EVar "single")) (EVar "spats")) (EVar "sbody")) (EVar "site"))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "emitMultiClauseFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "emitMultiClauseFn" ((PVar "e") (PVar "name") (PVar "clauses") (PVar "site")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EVar "clauses"))) (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "implParamEnvTyped") (EVar "arity")) (EVar "ptys")) (ELit (LInt 0)))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "arity")) (EVar "clauses")) (EVar "site"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "emitRawWorkerFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Loc") (TyFun (TyCon "RawWorker") (TyCon "Unit")))))))
(DFunDef false "emitRawWorkerFn" ((PVar "e") (PVar "name") (PVar "clauses") (PVar "site") (PCon "RawWorker" (PVar "arity") (PVar "ks") (PVar "rk"))) (EBlock (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "worker") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LRawWorker") (EVar "name")))) (DoLet false false (PVar "rty") (EApp (EVar "rawKindTy") (EVar "rk"))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "worker")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (EVar "rty")) (EApp (EApp (EVar "rawParamDecls") (EVar "ks")) (ELit (LInt 0)))) (EBinOp "++" (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name")) (EApp (EVar "workerAttrs") (EBinOp "::" (EVar "rk") (EVar "ks"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "self") (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "worker")) (EVar "arity")) (EVar "False")) (EVar "rk"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PTuple (PVar "pats") (PVar "body"))) ((GBool (EApp (EVar "allPVar") (EVar "pats")))) (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rawParamEnv") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "ptys")) (EVar "ks")) (ELit (LInt 0)))) (EVar "self")) (EApp (EApp (EApp (EVar "siteFtBody") (EVar "e")) (EVar "site")) (EVar "body")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rawParamEnv") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "clauseParamName")) (ERangeList (ELit (LInt 0)) (EVar "arity") false))) (EVar "ptys")) (EVar "ks")) (ELit (LInt 0)))) (EVar "self")) (EVar "arity")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rawClause") (EVar "ks"))) (EVar "clauses"))) (EVar "site"))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EMethodRef "map") (EVar "argParam")) (ERangeList (ELit (LInt 0)) (EVar "arity") false))) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "rawWrapperArgs") (EVar "e")) (EVar "ks")) (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "modifier") (EIf (EApp (EApp (EVar "sameRawKind") (EVar "rk")) (EVar "RawWord")) (EVar "TailCall") (EVar "NoTailCall"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "modifier")) (EApp (EVar "Generated") (EVar "worker"))) (EVar "rty")) (EVar "ops"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "wordOfRaw") (EVar "e")) (EVar "rk")) (EVar "r")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "workerAttrs" (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyCon "String")))
(DFunDef false "workerAttrs" ((PVar "ks")) (EIf (EApp (EApp (EDictApp "any") (EVar "isRawF64")) (EVar "ks")) (ELit (LString " \"function-inline-threshold\"=\"450\"")) (ELit (LString ""))))
(DTypeSig false "rawClause" (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "rawClause" ((PVar "ks") (PTuple (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filterMap") (EVar "identity")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PTuple (PVar "p") (PVar "k"))) (EMatch (EVar "p") (arm (PCon "PVar" PWild PWild PWild) ((GBool (EApp (EVar "isRawF64") (EVar "k")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "p")) (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "AGlobal"))))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "zip") (EVar "pats")) (EVar "ks"))))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "p") (PVar "k"))) (EIf (EApp (EVar "isRawF64") (EVar "k")) (EVar "PWild") (EVar "p")))) (EApp (EApp (EVar "zip") (EVar "pats")) (EVar "ks")))) (DoExpr (EMatch (EVar "named") (arm (PList) () (ETuple (EVar "kept") (EVar "body"))) (arm PWild () (ETuple (EVar "kept") (EApp (EVar "CBlock") (EBinOp "++" (EVar "named") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))))))
(DTypeSig false "rawParamDecls" (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "rawParamDecls" ((PList) PWild) (EListLit))
(DFunDef false "rawParamDecls" ((PCons (PVar "k") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "arg") (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EMatch (EVar "k") (arm (PCon "RawF64B") () (EBinOp "::" (EApp (EApp (EVar "LlvmParam") (ELit (LString "double"))) (EVar "arg")) (EBinOp "::" (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EBinOp "++" (EVar "arg") (ELit (LString "w")))) (EApp (EApp (EVar "rawParamDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (arm PWild () (EBinOp "::" (EApp (EApp (EVar "LlvmParam") (EApp (EVar "rawKindTy") (EVar "k"))) (EVar "arg")) (EApp (EApp (EVar "rawParamDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))
(DTypeSig false "rawWrapperArgs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "rawWrapperArgs" (PWild (PList) PWild) (EListLit))
(DFunDef false "rawWrapperArgs" ((PVar "e") (PCons (PVar "k") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "a") (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EMatch (EVar "k") (arm (PCon "RawF64B") () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "double")) (EVar "d")) (EBinOp "::" (ETuple (ELit (LString "i64")) (EVar "a")) (EApp (EApp (EApp (EVar "rawWrapperArgs") (EVar "e")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (arm PWild () (EBlock (DoLet false false (PVar "op") (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "rawKindTy") (EVar "k")) (EVar "op")) (EApp (EApp (EApp (EVar "rawWrapperArgs") (EVar "e")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))))
(DTypeSig false "rawParamEnv" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "rawParamEnv" ((PVar "e") (PCons (PVar "x") (PVar "rest")) (PVar "tys") (PCons (PVar "k") (PVar "ks")) (PVar "i")) (EBlock (DoLet false false (PVar "arg") (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))) (DoLet false false (PTuple (PVar "ty") (PVar "tys2")) (EMatch (EVar "tys") (arm (PCons (PVar "t") (PVar "ts")) () (ETuple (EVar "t") (EVar "ts"))) (arm (PList) () (ETuple (EVar "LTInt") (EListLit))))) (DoLet false false (PVar "lty") (EMatch (EVar "k") (arm (PCon "RawU64") () (EVar "LTU64U")) (arm (PCon "RawU32") () (EVar "LTU32U")) (arm (PCon "RawI32") () (EVar "LTI32U")) (arm (PCon "RawF64") () (EVar "LTFloatU")) (arm (PCon "RawF64B") () (EApp (EApp (EApp (EVar "openBoxSlot") (EVar "e")) (EVar "arg")) (EBinOp "++" (EVar "arg") (ELit (LString "w"))))) (arm (PCon "RawWord") () (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EVar "arg") (EVar "lty"))) (EApp (EApp (EApp (EApp (EApp (EVar "rawParamEnv") (EVar "e")) (EVar "rest")) (EVar "tys2")) (EVar "ks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DFunDef false "rawParamEnv" (PWild PWild PWild PWild PWild) (EVar "omEmpty"))
(DTypeSig false "emitFnClause" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitFnClause" ((PVar "e") (PVar "name") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "ptys") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") PWild)) () (EVar "ts")) (arm (PCon "None") () (EApp (EVar "allInt") (EVar "pats"))))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EVar "ptys")) (ELit (LInt 0)))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "paramDecls") (EVar "pats")) (ELit (LInt 0)))) (EApp (EApp (EVar "fnAttrs") (EVar "e")) (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EApp (EVar "listLen") (EVar "pats"))) (EVar "False")) (EVar "RawWord"))) (EVar "body"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString ""))))))
(DTypeSig false "allInt" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "LTy"))))
(DFunDef false "allInt" ((PList)) (EListLit))
(DFunDef false "allInt" ((PCons PWild (PVar "rest"))) (EBinOp "::" (EVar "LTInt") (EApp (EVar "allInt") (EVar "rest"))))
