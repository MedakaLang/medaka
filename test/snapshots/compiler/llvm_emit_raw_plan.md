# META
source_lines=512
stages=DESUGAR,MARK
# SOURCE
-- Which functions get a raw worker, a define that takes and returns unboxed numbers:
-- the fixpoint over the program's bodies that settles each parameter and result.

import backend.emit_support.{appParts, isTailCall}
import backend.float_reads.{FloatReads, floatReads}
import backend.llvm_emit_ctors.{isCtor}
import backend.llvm_emit_externs.{isAnyExtern, isFfiExtern}
import backend.llvm_emit_raw_exprs.{
  isTruncate32, u64Escapes, isW64RawKernel, floatComputes, argDoubles,
  scalarTagIsFloat, wordLocal, patsLocals, letLocals, stmtsLocals
}
import backend.llvm_emit_shapes.{letBinds, clauseArity, clausePairs, allPVar}
import backend.llvm_emit_sigs.{
  isKnownFn, canonFnName, sigLookup, rawWorkerReturning
}
import backend.llvm_emit_state.{Emit, withForeignRaw}
import backend.llvm_emit_static_types.{
  stampRow, patStamp, nthPat, bindPatsStamps, typeOf
}
import backend.llvm_emit_text.{runtimeName}
import backend.llvm_emit_types.{
  LTy(..), FnSig(..), isLocal, RawKind(..), RawWorker(..), rawKindOfStamp,
  isRawWord, isRawF64, sameRawKind, rawWorkerKey
}
import backend.trmc_analysis.{isTrmcFn}
import backend.trmc_analysis.{bindName, dispGroupOf, lastStmtExpr}
import frontend.ast.{Lit(..), Pat(..)}
import ir.core_ir.{
  CExpr(..), isRuntimeBoundHead, CBind(..), CClause(..), CArm(..),
  leadingDictParams
}
import ir.core_walk.{foldExpr, foldExprScoped, guardBinders, patBinders}
import list.{drop, mapWithIndex, zip}
import support.ordmap.{
  OrdMap, omDelete, omInsert, omLookup, omHasKey, omFromNames, omEmpty
}
import support.util.{reverseL, filterList, allList, listLen}
import types.runtime_types.{RuntimeType(..)}

-- The functions that return a closure whose result is a Float (`mkAdd base = (x => x
-- + base)`): one clause whose body is a lambda with a Float body.  A saturated call
-- of one yields a closure `recordFloatClosureResult` notes, so a call of that closure
-- is typed a Float.

export
collectFloatClosureFns : Emit -> List CBind -> List String
collectFloatClosureFns _ [] = []
collectFloatClosureFns e ((CBind name ((CClause pats body) :: []) _ _) :: rest) =
  if isFloatClosureBody e pats body then
    name :: collectFloatClosureFns e rest
  else
    collectFloatClosureFns e rest
collectFloatClosureFns e (_ :: rest) = collectFloatClosureFns e rest

-- a function body that is a lambda whose own body is a Float, read under the
-- function's and the lambda's parameter stamps
isFloatClosureBody : Emit -> List Pat -> CExpr -> Bool
isFloatClosureBody e pats (CLam lpats lamBody) =
  match typeOf e (bindPatsStamps e omEmpty (pats ++ lpats)) lamBody
    LTFloat => True
    _ => False
isFloatClosureBody _ _ _ = False

-- Which functions get one: a single clause of plain-variable parameters, no
-- dictionary parameters, a declared signature (`brSigned`: an inferred type never
-- changes a function's calling convention) whose stamps give a parameter or the
-- result a `U64`, `U32` or `I32` and nothing a `Float` (whose own worker is
-- `collectFloatWorkers`'s), and none of the shapes emitFn routes elsewhere (a dispatch-group
-- member, a TRMC loop, an eta-saturated method body).
rawWorkerOf : Emit -> Bool -> CBind -> Option RawWorker
rawWorkerOf e refine (CBind name [CClause pats body] _ bid) =
  let row = stampRow e bid
  if row.brSigned then
    let arity = listLen pats
    let ret = optionOr RTValue row.brReturns
    let rk = rawKindOfStamp ret
    let paramStamps = map (patStamp e) pats
    let declared = map rawKindOfStamp paramStamps
    let ks =
      if refine then
        refineU64Params e (sameRawKind rk RawU64) body pats declared
      else
        declared
    if arity > 0
      && (any (k => not (isRawWord k)) ks || not (isRawWord rk))
      && allPVar pats
      && leadingDictParams pats == 0
      && not (any (== RTFloat) paramStamps)
      && ret /= RTFloat
      && isNone (dispGroupOf !e.gDispGroups name)
      && not (isTrmcFn e.trmc name)
      && (not refine || isRawWord rk || rawRetOk e name pats rk body) then
      Some (RawWorker arity ks rk)
    else
      None
  else
    None
rawWorkerOf _ _ _ = None

-- A U64 parameter stays raw only if no occurrence would box it, and a raw
-- result only if its tail calls stay tail calls (`rawRetOk`); both depend on
-- which positions of the functions called are raw.  The first pass takes every
-- declared position as raw; later passes re-derive each worker against the
-- previous pass's map until it stops changing (a pass only ever turns a raw
-- position into a word, so this ends).  The map is sound at every pass, since
-- every call site reads the final one; the passes decide how many boxes and
-- which tail calls are left.
export
collectRawWorkers : Emit -> List CBind -> OrdMap RawWorker
collectRawWorkers e binds =
  let first = collectRawWorkersPass e False binds
  e.rawWorkers := withForeignRaw e first
  -- a later pass only takes raw positions away, so it finds no function the first
  -- did not
  let candidates = filterList (b => omHasKey (bindName b) first) binds
  refineRawWorkers e candidates (rawWorkerKey first) 20

refineRawWorkers : Emit -> List CBind -> String -> Int -> OrdMap RawWorker
refineRawWorkers e binds prevKey0 fuel0 = go prevKey0 fuel0
  where
    go prevKey fuel =
      let next = collectRawWorkersPass e True binds
      let key = rawWorkerKey next
      if key == prevKey || fuel <= 0 then
        next
      else
        e.rawWorkers := withForeignRaw e next
        go key (fuel - 1)

-- A raw result is kept only when every call in tail position returns without
-- a box or a retag between it and the `ret`: a call of a worker whose result is
-- raw of the same kind, the function's own included, which `emitTailLeaf` makes a
-- `musttail`.  Any other tail call would box its result before returning, which
-- is no longer a tail call, so a deep recursion through it (a mutual recursion
-- through an ordinary function) would grow the stack where the uniform define
-- loops.  Such a function keeps its boxed entry.
rawRetOk : Emit -> String -> List Pat -> RawKind -> CExpr -> Bool
rawRetOk e self pats k body = allTailLeaves e ok (patsLocals pats omEmpty) body
  where
    arity = listLen pats
    ok env (CApp (CVar f _) args _) =
      let name = canonFnName e f
      let n = listLen args
      if isLocal env f then
        False
      else if name == self then
        n == arity
      else if isKnownFn e name then
        isSome (rawWorkerReturning e f n k)
      else
        let key = runtimeName e f
        isW64RawKernel key n || n == 1 && isTruncate32 key
    ok _ (CApp _ _ _) = False
    ok _ _ = True

-- Whether [ok] holds of every leaf `emitFnBody`'s descent reaches in tail position
-- in [ex], each given the locals in force there with their types; [env] holds
-- those in force at [ex].
allTailLeaves : Emit ->
  (OrdMap (String, LTy) -> CExpr -> Bool) ->
  OrdMap (String, LTy) ->
  CExpr ->
  Bool
allTailLeaves e ok env0 ex0 = go env0 ex0
  where
    go env (CIf _ t f) = go env t && go env f
    go env (CDecision _ arms _) = allList (goArm env) arms
    go env (CLet recF pat e1 e2) =
      if letBinds recF pat e1 then
        go (letLocals e pat e1 env) e2
      else
        ok env (CLet recF pat e1 e2)
    go env (CLetGroup binds body) =
      go (fold (acc b => wordLocal (bindName b) acc) env binds) body
    go env (CBlock stmts) = match lastStmtExpr stmts
      Some last => go (stmtsLocals e stmts env) last
      None => ok env (CBlock stmts)
    go env ex = ok env ex
    goArm env (CArm pat guards body) =
      go
        (fold
          (acc x => wordLocal x acc)
          (patsLocals [pat] env)
          (flatMap guardBinders guards))
        body
    goArm _ (CArmAlt _ _ _) = True

collectRawWorkersPass : Emit -> Bool -> List CBind -> OrdMap RawWorker
collectRawWorkersPass e refine xs0 = go xs0
  where
    go [] = omEmpty
    go (b :: rest) = match rawWorkerOf e refine b
      Some w => omInsert (bindName b) w (go rest)
      None => go rest

-- each declared `U64` parameter that some occurrence would box becomes a word.
refineU64Params : Emit ->
  Bool ->
  CExpr ->
  List Pat ->
  List RawKind ->
  List RawKind
refineU64Params e retRaw body pats0 kinds0 = go pats0 kinds0
  where
    go ((PVar x _ _) :: ps) (RawU64 :: ks) =
      let k = if u64Escapes e x retRaw body == 0 then RawU64 else RawWord
      k :: go ps ks
    go (_ :: ps) (k :: ks) = k :: go ps ks
    go _ ks = ks

-- A Float parameter is taken as a double when the body reads it as one: in
-- arithmetic, in a comparison, or by passing it on to such a position; or when a
-- self-call passes one the call has just computed.  Every clause must bind the
-- position to a variable or ignore it.  If the body also reads the parameter as
-- a word (stores, returns or captures it), its box travels beside the double
-- (RawF64B), so a Float that came with a box is never boxed again and one that
-- did not is boxed at the first such read.  A parameter the body only stores
-- stays a word.
--
-- A Float result is returned as a double, beside its box when it has one, when
-- the body computes it at some leaf and every call in tail position can stay a
-- tail call (`floatRetOk`).
--
-- A stamp says what is a Float.  A specialised copy of a polymorphic function has
-- stamps that say nothing (`Unstamped`); there an operation stamped Float, a
-- parameter already known to be one, or a leaf that computes one says it, and
-- holds for every call, as a parameter has one type.
--
-- No annotation is needed: whatever a worker takes, a caller that does not know
-- it calls the word entry.
data FloatFn = FloatFn {
  ffnName : String,
  ffnArity : Int,
  ffnClauses : List (List Pat, CExpr),
  ffnParams : List FloatStamp,
  ffnResult : FloatStamp,
}

data FloatStamp = StampedFloat | Unstamped | NotFloat

-- [b] as a candidate for a float worker: not a function another worker or
-- another lowering takes, nor one with dictionary parameters.
floatFnOf : Emit -> CBind -> Option FloatFn
floatFnOf e (CBind name clauses _ _) =
  let pairs = clausePairs clauses
  let (ptys, rty) = match sigLookup e name
    Some (FnSig ts r) => (ts, r)
    None => ([], LTInt)
  let stamp i ty = if rawAt pairs i then floatStamp ty else NotFloat
  let params = mapWithIndex stamp ptys
  let stamps = floatStamp rty :: params
  if (any isStampedFloat stamps
      || any isUnstamped stamps && any ((_, body) => usesFloat body) pairs)
    && isNone (omLookup name !e.rawWorkers)
    && all ((pats, _) => leadingDictParams pats == 0) pairs
    && isNone (dispGroupOf !e.gDispGroups name)
    && not (isTrmcFn e.trmc name) then
    Some FloatFn {
      ffnName = name,
      ffnArity = clauseArity pairs,
      ffnClauses = pairs,
      ffnParams = params,
      ffnResult = floatStamp rty,
    }
  else
    None

floatStamp : LTy -> FloatStamp
floatStamp LTFloat = StampedFloat
floatStamp LTNum = Unstamped
floatStamp _ = NotFloat

isStampedFloat : FloatStamp -> Bool
isStampedFloat StampedFloat = True
isStampedFloat _ = False

isUnstamped : FloatStamp -> Bool
isUnstamped Unstamped = True
isUnstamped _ = False

-- whether [body] holds an operation stamped Float.
usesFloat : CExpr -> Bool
usesFloat body =
  foldExpr
    (found node =>
      found
        || (match node
          CBinPrim _ _ _ tag _ => scalarTagIsFloat tag
          CUnOp _ _ tag _ => scalarTagIsFloat tag
          _ => False))
    False
    body

-- whether every clause binds position [i] to a variable or ignores it.
rawAt : List (List Pat, CExpr) -> Int -> Bool
rawAt clauses i =
  all
    ((pats, _) => match nthPat pats i
      Some (PVar _ _ _) => True
      Some PWild => True
      _ => False)
    clauses

-- Add the float workers of [binds] to `e.rawWorkers`.  Each step reads the
-- workers the last one left there, so a loop runs until a pass changes nothing.
-- The first finds the Floats: a position turns raw there and never back, so that
-- what it reads of another function is a fact about its type.  Then a result only
-- turns from raw to word and a parameter only from double to double with box,
-- so each loop ends.  Every loop is capped.  Any choice of the parameters is sound;
-- the results must reach their fixed point, since a tail call relies on its
-- callee's, so past the cap all of them are words.
export
collectFloatWorkers : Emit -> List CBind -> Unit
collectFloatWorkers e binds =
  let fns = filterMap (floatFnOf e) binds
  each (startFloatWorker e) fns
  settle (_ => anyChange (findFloats e) fns) (_ => ())
  settle (_ => settleReturns e fns) (_ => each (returnWord e) fns)
  settle (_ => anyChange (boxParams e) fns) (_ => ())
  each (dropWordWorker e) fns

-- the worker a candidate starts from: its result raw when stamped Float.
startFloatWorker : Emit -> FloatFn -> Unit
startFloatWorker e fn =
  let ret = if isStampedFloat fn.ffnResult then RawF64B else RawWord
  setFloatWorker e fn (map (_ => RawWord) fn.ffnParams) ret

setFloatWorker : Emit -> FloatFn -> List RawKind -> RawKind -> Unit
setFloatWorker e fn kinds ret =
  e.rawWorkers :=
    omInsert fn.ffnName (RawWorker fn.ffnArity kinds ret) !e.rawWorkers

-- Turn raw each position of [fn] seen to be a Float the body computes with, and
-- its result when a leaf computes one: whether there was one.
findFloats : Emit -> FloatFn -> Bool
findFloats e fn =
  let params = settleParams e readsAsDouble RawWord RawF64 fn
  match (floatWorkerNow e fn, fn.ffnResult)
    ((kinds, RawWord), Unstamped) if computesResult e fn =>
      setFloatWorker e fn kinds RawF64B
      True
    _ => params

floatWorkerNow : Emit -> FloatFn -> (List RawKind, RawKind)
floatWorkerNow e fn = match omLookup fn.ffnName !e.rawWorkers
  Some (RawWorker _ kinds ret) => (kinds, ret)
  None => ([], RawWord)

-- Run [pass] until it reports no change; [giveUp] when twenty runs each did.
settle : (Unit -> Bool) -> (Unit -> Unit) -> Unit
settle pass giveUp = go 20
  where
    go 0 = giveUp ()
    go fuel = if pass () then go (fuel - 1)

returnWord : Emit -> FloatFn -> Unit
returnWord e fn =
  let (kinds, _) = floatWorkerNow e fn
  setFloatWorker e fn kinds RawWord

-- give each double parameter that the body reads as a word its box beside it.
boxParams : Emit -> FloatFn -> Bool
boxParams e fn = settleParams e readsAsWord RawF64 RawF64B fn

-- [f] on every element, whatever the others answer: whether it changed any.
anyChange : (a -> Bool) -> List a -> Bool
anyChange f xs = fold (changed x => f x || changed) False xs

-- Take the raw result from each function that cannot keep it, last function
-- first and then first function first, so a chain of calls settles in one pass
-- whichever way it runs.
settleReturns : Emit -> List FloatFn -> Bool
settleReturns e fns =
  let demote fn = match floatWorkerNow e fn
    (_, RawF64B) if not (floatRetOk e fn && computesResult e fn) =>
      returnWord e fn
      True
    _ => False
  let backward = anyChange demote (reverseL fns)
  let forward = anyChange demote fns
  backward || forward

-- Whether each call in tail position in [fn] stays a tail call when the result is
-- a double and its box: a call of a function whose worker returns the same, or
-- one that is no transfer of control anyway (an extern).
floatRetOk : Emit -> FloatFn -> Bool
floatRetOk e fn =
  allFloatLeaves
    e
    (env leaf => not (isTailCall leaf) || not (transfers e env leaf))
    fn

transfers : Emit -> OrdMap (String, LTy) -> CExpr -> Bool
transfers e env leaf = match appParts leaf
  (CVar f _, args, _) =>
    if isLocal env f || isRuntimeBoundHead f then
      True
    else if isAnyExtern e f || isFfiExtern e f || isCtor e f then
      False
    else
      isNone (rawWorkerReturning e f (listLen args) RawF64B)
  _ => True

-- Whether some leaf of [fn] that is not its own call computes a double.
computesResult : Emit -> FloatFn -> Bool
computesResult e fn = not (allFloatLeaves e (env leaf => isSelfCall env leaf || not (floatComputes e env leaf)) fn)
  where
    isSelfCall env leaf = match appParts leaf
      (CVar f _, _, _) => not (isLocal env f) && canonFnName e f == fn.ffnName
      _ => False

allFloatLeaves : Emit ->
  (OrdMap (String, LTy) -> CExpr -> Bool) ->
  FloatFn ->
  Bool
allFloatLeaves e ok fn =
  let (kinds, _) = floatWorkerNow e fn
  all
    ((pats, body) => allTailLeaves e ok (paramLocals pats kinds) body)
    fn.ffnClauses

-- the parameters of one clause, those taken as a double typed so.
paramLocals : List Pat -> List RawKind -> OrdMap (String, LTy)
paramLocals (p :: ps) (k :: ks) = match (p, isRawF64 k)
  (PVar x _ _, True) => omInsert x ("", LTFloatU) (paramLocals ps ks)
  _ => patsLocals [p] (paramLocals ps ks)
paramLocals pats [] = patsLocals pats omEmpty
paramLocals [] _ = omEmpty

-- Turn each position of [fn] that is of kind [from] and that [wants] picks into
-- kind [to]: whether there was one.
settleParams : Emit ->
  (Emit -> FloatFn -> FloatStamp -> Int -> Bool) ->
  RawKind ->
  RawKind ->
  FloatFn ->
  Bool
settleParams e wants from to fn =
  let (kinds, ret) = floatWorkerNow e fn
  let turned =
    mapWithIndex
      (i (stamp, k) => sameRawKind k from && wants e fn stamp i)
      (zip fn.ffnParams kinds)
  if any identity turned then
    setFloatWorker
      e
      fn
      (map ((turn, k) => if turn then to else k) (zip turned kinds))
      ret
    True
  else
    False

-- An unstamped position is a Float when the body reads it as one.  That a
-- self-call computes one there does not say so: polymorphic recursion may pass
-- another type.
readsAsDouble : Emit -> FloatFn -> FloatStamp -> Int -> Bool
readsAsDouble _ _ NotFloat _ = False
readsAsDouble e fn stamp i =
  any
      ((pats, body) => match nthPat pats i
        Some (PVar x _ _) => (paramReads e pats body x).asDouble
        _ => False)
      fn.ffnClauses
    || isStampedFloat stamp
      && any ((pats, body) => recomputes e fn i pats body) fn.ffnClauses

-- whether a self-call in the clause of [pats] and [body] passes a Float it
-- computes at position [i].
recomputes : Emit -> FloatFn -> Int -> List Pat -> CExpr -> Bool
recomputes e fn i pats body =
  foldExprScoped
    (locals found node =>
      found
        || (match appParts node
          (CVar f _, args, _) =>
            not (omHasKey f locals)
              && canonFnName e f == fn.ffnName
              && listLen args == fn.ffnArity
              && floatComputes e omEmpty (nthArg args i)
          _ => False))
    (omFromNames (flatMap patBinders pats) omEmpty)
    False
    body

nthArg : List CExpr -> Int -> CExpr
nthArg args i = match drop i args
  a :: _ => a
  [] => CLit LUnit

readsAsWord : Emit -> FloatFn -> FloatStamp -> Int -> Bool
readsAsWord e fn _ i =
  any
    ((pats, body) => match nthPat pats i
      Some (PVar x _ _) => (paramReads e pats body x).asWord > 0
      _ => False)
    fn.ffnClauses

-- the reads of the parameter [x] in the clause of [pats] and [body].
paramReads : Emit -> List Pat -> CExpr -> String -> FloatReads
paramReads e pats body x =
  floatReads (argDoubles e (patsLocals pats omEmpty)) wholeBody x body

wholeBody : Int
wholeBody = intMaxBound

-- A function with neither a double parameter nor a raw result needs no worker.
dropWordWorker : Emit -> FloatFn -> Unit
dropWordWorker e fn =
  let (kinds, ret) = floatWorkerNow e fn
  if all isRawWord (ret :: kinds) then
    e.rawWorkers := omDelete fn.ffnName !e.rawWorkers
# DESUGAR
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isTailCall" false))))
(DUse false (UseGroup ("backend" "float_reads") ((mem "FloatReads" false) (mem "floatReads" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "isCtor" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "isAnyExtern" false) (mem "isFfiExtern" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_exprs") ((mem "isTruncate32" false) (mem "u64Escapes" false) (mem "isW64RawKernel" false) (mem "floatComputes" false) (mem "argDoubles" false) (mem "scalarTagIsFloat" false) (mem "wordLocal" false) (mem "patsLocals" false) (mem "letLocals" false) (mem "stmtsLocals" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "letBinds" false) (mem "clauseArity" false) (mem "clausePairs" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "isKnownFn" false) (mem "canonFnName" false) (mem "sigLookup" false) (mem "rawWorkerReturning" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "withForeignRaw" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "stampRow" false) (mem "patStamp" false) (mem "nthPat" false) (mem "bindPatsStamps" false) (mem "typeOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "isLocal" false) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindOfStamp" false) (mem "isRawWord" false) (mem "isRawF64" false) (mem "sameRawKind" false) (mem "rawWorkerKey" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "isTrmcFn" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false) (mem "dispGroupOf" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "isRuntimeBoundHead" false) (mem "CBind" true) (mem "CClause" true) (mem "CArm" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "foldExprScoped" false) (mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "mapWithIndex" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "allList" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "collectFloatClosureFns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "collectFloatClosureFns" (PWild (PList)) (EListLit))
(DFunDef false "collectFloatClosureFns" ((PVar "e") (PCons (PCon "CBind" (PVar "name") (PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PList)) PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EApp (EVar "isFloatClosureBody") (EVar "e")) (EVar "pats")) (EVar "body")) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EVar "rest"))) (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EVar "rest"))))
(DFunDef false "collectFloatClosureFns" ((PVar "e") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EVar "rest")))
(DTypeSig false "isFloatClosureBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isFloatClosureBody" ((PVar "e") (PVar "pats") (PCon "CLam" (PVar "lpats") (PVar "lamBody"))) (EMatch (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "omEmpty")) (EBinOp "++" (EVar "pats") (EVar "lpats")))) (EVar "lamBody")) (arm (PCon "LTFloat") () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "isFloatClosureBody" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "rawWorkerOf" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "RawWorker"))))))
(DFunDef false "rawWorkerOf" ((PVar "e") (PVar "refine") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild (PVar "bid"))) (EBlock (DoLet false false (PVar "row") (EApp (EApp (EVar "stampRow") (EVar "e")) (EVar "bid"))) (DoExpr (EIf (EFieldAccess (EVar "row") "brSigned") (EBlock (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "ret") (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EFieldAccess (EVar "row") "brReturns"))) (DoLet false false (PVar "rk") (EApp (EVar "rawKindOfStamp") (EVar "ret"))) (DoLet false false (PVar "paramStamps") (EApp (EApp (EVar "map") (EApp (EVar "patStamp") (EVar "e"))) (EVar "pats"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "map") (EVar "rawKindOfStamp")) (EVar "paramStamps"))) (DoLet false false (PVar "ks") (EIf (EVar "refine") (EApp (EApp (EApp (EApp (EApp (EVar "refineU64Params") (EVar "e")) (EApp (EApp (EVar "sameRawKind") (EVar "rk")) (EVar "RawU64"))) (EVar "body")) (EVar "pats")) (EVar "declared")) (EVar "declared"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EVar "isRawWord") (EVar "k"))))) (EVar "ks")) (EApp (EVar "not") (EApp (EVar "isRawWord") (EVar "rk"))))) (EApp (EVar "allPVar") (EVar "pats"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "RTFloat")))) (EVar "paramStamps")))) (EBinOp "/=" (EVar "ret") (EVar "RTFloat"))) (EApp (EVar "isNone") (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EVar "isTrmcFn") (EFieldAccess (EVar "e") "trmc")) (EVar "name")))) (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EVar "refine")) (EApp (EVar "isRawWord") (EVar "rk"))) (EApp (EApp (EApp (EApp (EApp (EVar "rawRetOk") (EVar "e")) (EVar "name")) (EVar "pats")) (EVar "rk")) (EVar "body")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "RawWorker") (EVar "arity")) (EVar "ks")) (EVar "rk"))) (EVar "None")))) (EVar "None")))))
(DFunDef false "rawWorkerOf" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "collectRawWorkers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))))
(DFunDef false "collectRawWorkers" ((PVar "e") (PVar "binds")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "collectRawWorkersPass") (EVar "e")) (EVar "False")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "withForeignRaw") (EVar "e")) (EVar "first")))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EVar "first")))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refineRawWorkers") (EVar "e")) (EVar "candidates")) (EApp (EVar "rawWorkerKey") (EVar "first"))) (ELit (LInt 20))))))
(DTypeSig false "refineRawWorkers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))))))
(DFunDef false "refineRawWorkers" ((PVar "e") (PVar "binds") (PVar "prevKey0") (PVar "fuel0")) (ELetGroup ((lgb "go" (clause ((PVar "prevKey") (PVar "fuel")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "collectRawWorkersPass") (EVar "e")) (EVar "True")) (EVar "binds"))) (DoLet false false (PVar "key") (EApp (EVar "rawWorkerKey") (EVar "next"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "key") (EVar "prevKey")) (EBinOp "<=" (EVar "fuel") (ELit (LInt 0)))) (EVar "next") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "withForeignRaw") (EVar "e")) (EVar "next")))) (DoExpr (EApp (EApp (EVar "go") (EVar "key")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))))))))))) (EApp (EApp (EVar "go") (EVar "prevKey0")) (EVar "fuel0"))))
(DTypeSig false "rawRetOk" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "rawRetOk" ((PVar "e") (PVar "self") (PVar "pats") (PVar "k") (PVar "body")) (ELetGroup ((lgb "arity" (clause () (EApp (EVar "listLen") (EVar "pats")))) (lgb "ok" (clause ((PVar "env") (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild)) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EVar "False") (EIf (EBinOp "==" (EVar "name") (EVar "self")) (EBinOp "==" (EVar "n") (EVar "arity")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EVar "n")) (EVar "k"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "isW64RawKernel") (EVar "key")) (EVar "n")) (EBinOp "&&" (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EApp (EVar "isTruncate32") (EVar "key")))))))))))) (clause (PWild (PCon "CApp" PWild PWild PWild)) (EVar "False")) (clause (PWild PWild) (EVar "True")))) (EApp (EApp (EApp (EApp (EVar "allTailLeaves") (EVar "e")) (EVar "ok")) (EApp (EApp (EVar "patsLocals") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))
(DTypeSig false "allTailLeaves" (TyFun (TyCon "Emit") (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "allTailLeaves" ((PVar "e") (PVar "ok") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (clause ((PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "allList") (EApp (EVar "goArm") (EVar "env"))) (EVar "arms"))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "letLocals") (EVar "e")) (EVar "pat")) (EVar "e1")) (EVar "env"))) (EVar "e2")) (EApp (EApp (EVar "ok") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "wordLocal") (EApp (EVar "bindName") (EVar "b"))) (EVar "acc")))) (EVar "env")) (EVar "binds"))) (EVar "body"))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "stmtsLocals") (EVar "e")) (EVar "stmts")) (EVar "env"))) (EVar "last"))) (arm (PCon "None") () (EApp (EApp (EVar "ok") (EVar "env")) (EApp (EVar "CBlock") (EVar "stmts")))))) (clause ((PVar "env") (PVar "ex")) (EApp (EApp (EVar "ok") (EVar "env")) (EVar "ex")))) (lgb "goArm" (clause ((PVar "env") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "acc")))) (EApp (EApp (EVar "patsLocals") (EListLit (EVar "pat"))) (EVar "env"))) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards")))) (EVar "body"))) (clause (PWild (PCon "CArmAlt" PWild PWild PWild)) (EVar "True")))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ex0"))))
(DTypeSig false "collectRawWorkersPass" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "RawWorker"))))))
(DFunDef false "collectRawWorkersPass" ((PVar "e") (PVar "refine") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "omEmpty")) (clause ((PCons (PVar "b") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "rawWorkerOf") (EVar "e")) (EVar "refine")) (EVar "b")) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (EVar "w")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "refineU64Params" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyApp (TyCon "List") (TyCon "RawKind"))))))))
(DFunDef false "refineU64Params" ((PVar "e") (PVar "retRaw") (PVar "body") (PVar "pats0") (PVar "kinds0")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "ps")) (PCons (PCon "RawU64") (PVar "ks"))) (EBlock (DoLet false false (PVar "k") (EIf (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "retRaw")) (EVar "body")) (ELit (LInt 0))) (EVar "RawU64") (EVar "RawWord"))) (DoExpr (EBinOp "::" (EVar "k") (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")))))) (clause ((PCons PWild (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")))) (clause (PWild (PVar "ks")) (EVar "ks")))) (EApp (EApp (EVar "go") (EVar "pats0")) (EVar "kinds0"))))
(DData Private "FloatFn" () ((variant "FloatFn" (ConNamed (field "ffnName" (TyCon "String")) (field "ffnArity" (TyCon "Int")) (field "ffnClauses" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) (field "ffnParams" (TyApp (TyCon "List") (TyCon "FloatStamp"))) (field "ffnResult" (TyCon "FloatStamp"))))) ())
(DData Private "FloatStamp" () ((variant "StampedFloat" (ConPos)) (variant "Unstamped" (ConPos)) (variant "NotFloat" (ConPos))) ())
(DTypeSig false "floatFnOf" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "FloatFn")))))
(DFunDef false "floatFnOf" ((PVar "e") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "pairs") (EApp (EVar "clausePairs") (EVar "clauses"))) (DoLet false false (PTuple (PVar "ptys") (PVar "rty")) (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") (PVar "r"))) () (ETuple (EVar "ts") (EVar "r"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "LTInt"))))) (DoLet false true (PVar "stamp") (ELam ((PVar "i")) (ELam ((PVar "ty")) (EIf (EApp (EApp (EVar "rawAt") (EVar "pairs")) (EVar "i")) (EApp (EVar "floatStamp") (EVar "ty")) (EVar "NotFloat"))))) (DoLet false false (PVar "params") (EApp (EApp (EVar "mapWithIndex") (EVar "stamp")) (EVar "ptys"))) (DoLet false false (PVar "stamps") (EBinOp "::" (EApp (EVar "floatStamp") (EVar "rty")) (EVar "params"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "any") (EVar "isStampedFloat")) (EVar "stamps")) (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "isUnstamped")) (EVar "stamps")) (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "body"))) (EApp (EVar "usesFloat") (EVar "body")))) (EVar "pairs")))) (EApp (EVar "isNone") (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "pats") PWild)) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))) (EVar "pairs"))) (EApp (EVar "isNone") (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EVar "isTrmcFn") (EFieldAccess (EVar "e") "trmc")) (EVar "name")))) (EApp (EVar "Some") (ERecordCreate "FloatFn" ((fa "ffnName" (EVar "name")) (fa "ffnArity" (EApp (EVar "clauseArity") (EVar "pairs"))) (fa "ffnClauses" (EVar "pairs")) (fa "ffnParams" (EVar "params")) (fa "ffnResult" (EApp (EVar "floatStamp") (EVar "rty")))))) (EVar "None")))))
(DTypeSig false "floatStamp" (TyFun (TyCon "LTy") (TyCon "FloatStamp")))
(DFunDef false "floatStamp" ((PCon "LTFloat")) (EVar "StampedFloat"))
(DFunDef false "floatStamp" ((PCon "LTNum")) (EVar "Unstamped"))
(DFunDef false "floatStamp" (PWild) (EVar "NotFloat"))
(DTypeSig false "isStampedFloat" (TyFun (TyCon "FloatStamp") (TyCon "Bool")))
(DFunDef false "isStampedFloat" ((PCon "StampedFloat")) (EVar "True"))
(DFunDef false "isStampedFloat" (PWild) (EVar "False"))
(DTypeSig false "isUnstamped" (TyFun (TyCon "FloatStamp") (TyCon "Bool")))
(DFunDef false "isUnstamped" ((PCon "Unstamped")) (EVar "True"))
(DFunDef false "isUnstamped" (PWild) (EVar "False"))
(DTypeSig false "usesFloat" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "usesFloat" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "found") (PVar "node")) (EBinOp "||" (EVar "found") (EMatch (EVar "node") (arm (PCon "CBinPrim" PWild PWild PWild (PVar "tag") PWild) () (EApp (EVar "scalarTagIsFloat") (EVar "tag"))) (arm (PCon "CUnOp" PWild PWild (PVar "tag") PWild) () (EApp (EVar "scalarTagIsFloat") (EVar "tag"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "body")))
(DTypeSig false "rawAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "rawAt" ((PVar "clauses") (PVar "i")) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "pats") PWild)) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PCon "PVar" PWild PWild PWild)) () (EVar "True")) (arm (PCon "Some" (PCon "PWild")) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "clauses")))
(DTypeSig true "collectFloatWorkers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "collectFloatWorkers" ((PVar "e") (PVar "binds")) (EBlock (DoLet false false (PVar "fns") (EApp (EApp (EVar "filterMap") (EApp (EVar "floatFnOf") (EVar "e"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "startFloatWorker") (EVar "e"))) (EVar "fns"))) (DoExpr (EApp (EApp (EVar "settle") (ELam (PWild) (EApp (EApp (EVar "anyChange") (EApp (EVar "findFloats") (EVar "e"))) (EVar "fns")))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "settle") (ELam (PWild) (EApp (EApp (EVar "settleReturns") (EVar "e")) (EVar "fns")))) (ELam (PWild) (EApp (EApp (EVar "each") (EApp (EVar "returnWord") (EVar "e"))) (EVar "fns"))))) (DoExpr (EApp (EApp (EVar "settle") (ELam (PWild) (EApp (EApp (EVar "anyChange") (EApp (EVar "boxParams") (EVar "e"))) (EVar "fns")))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "dropWordWorker") (EVar "e"))) (EVar "fns")))))
(DTypeSig false "startFloatWorker" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Unit"))))
(DFunDef false "startFloatWorker" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PVar "ret") (EIf (EApp (EVar "isStampedFloat") (EFieldAccess (EVar "fn") "ffnResult")) (EVar "RawF64B") (EVar "RawWord"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "RawWord"))) (EFieldAccess (EVar "fn") "ffnParams"))) (EVar "ret")))))
(DTypeSig false "setFloatWorker" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "RawKind") (TyCon "Unit"))))))
(DFunDef false "setFloatWorker" ((PVar "e") (PVar "fn") (PVar "kinds") (PVar "ret")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "fn") "ffnName")) (EApp (EApp (EApp (EVar "RawWorker") (EFieldAccess (EVar "fn") "ffnArity")) (EVar "kinds")) (EVar "ret"))) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))))
(DTypeSig false "findFloats" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "findFloats" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EApp (EApp (EApp (EVar "settleParams") (EVar "e")) (EVar "readsAsDouble")) (EVar "RawWord")) (EVar "RawF64")) (EVar "fn"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn")) (EFieldAccess (EVar "fn") "ffnResult")) (arm (PTuple (PTuple (PVar "kinds") (PCon "RawWord")) (PCon "Unstamped")) ((GBool (EApp (EApp (EVar "computesResult") (EVar "e")) (EVar "fn")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EVar "kinds")) (EVar "RawF64B"))) (DoExpr (EVar "True")))) (arm PWild () (EVar "params"))))))
(DTypeSig false "floatWorkerNow" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyTuple (TyApp (TyCon "List") (TyCon "RawKind")) (TyCon "RawKind")))))
(DFunDef false "floatWorkerNow" ((PVar "e") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "fn") "ffnName")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))) (arm (PCon "Some" (PCon "RawWorker" PWild (PVar "kinds") (PVar "ret"))) () (ETuple (EVar "kinds") (EVar "ret"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "RawWord")))))
(DTypeSig false "settle" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "settle" ((PVar "pass") (PVar "giveUp")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (EApp (EVar "giveUp") (ELit LUnit))) (clause ((PVar "fuel")) (EIf (EApp (EVar "pass") (ELit LUnit)) (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 20)))))
(DTypeSig false "returnWord" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Unit"))))
(DFunDef false "returnWord" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") PWild) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EVar "kinds")) (EVar "RawWord")))))
(DTypeSig false "boxParams" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "boxParams" ((PVar "e") (PVar "fn")) (EApp (EApp (EApp (EApp (EApp (EVar "settleParams") (EVar "e")) (EVar "readsAsWord")) (EVar "RawF64")) (EVar "RawF64B")) (EVar "fn")))
(DTypeSig false "anyChange" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "anyChange" ((PVar "f") (PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "changed") (PVar "x")) (EBinOp "||" (EApp (EVar "f") (EVar "x")) (EVar "changed")))) (EVar "False")) (EVar "xs")))
(DTypeSig false "settleReturns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "FloatFn")) (TyCon "Bool"))))
(DFunDef false "settleReturns" ((PVar "e") (PVar "fns")) (EBlock (DoLet false true (PVar "demote") (ELam ((PVar "fn")) (EMatch (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn")) (arm (PTuple PWild (PCon "RawF64B")) ((GBool (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "floatRetOk") (EVar "e")) (EVar "fn")) (EApp (EApp (EVar "computesResult") (EVar "e")) (EVar "fn")))))) (EBlock (DoExpr (EApp (EApp (EVar "returnWord") (EVar "e")) (EVar "fn"))) (DoExpr (EVar "True")))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "backward") (EApp (EApp (EVar "anyChange") (EVar "demote")) (EApp (EVar "reverseL") (EVar "fns")))) (DoLet false false (PVar "forward") (EApp (EApp (EVar "anyChange") (EVar "demote")) (EVar "fns"))) (DoExpr (EBinOp "||" (EVar "backward") (EVar "forward")))))
(DTypeSig false "floatRetOk" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "floatRetOk" ((PVar "e") (PVar "fn")) (EApp (EApp (EApp (EVar "allFloatLeaves") (EVar "e")) (ELam ((PVar "env") (PVar "leaf")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isTailCall") (EVar "leaf"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "transfers") (EVar "e")) (EVar "env")) (EVar "leaf")))))) (EVar "fn")))
(DTypeSig false "transfers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "transfers" ((PVar "e") (PVar "env") (PVar "leaf")) (EMatch (EApp (EVar "appParts") (EVar "leaf")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) () (EIf (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EVar "isRuntimeBoundHead") (EVar "f"))) (EVar "True") (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "f")) (EApp (EApp (EVar "isFfiExtern") (EVar "e")) (EVar "f"))) (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "f"))) (EVar "False") (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "listLen") (EVar "args"))) (EVar "RawF64B")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "computesResult" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "computesResult" ((PVar "e") (PVar "fn")) (ELetGroup ((lgb "isSelfCall" (clause ((PVar "env") (PVar "leaf")) (EMatch (EApp (EVar "appParts") (EVar "leaf")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f"))) (EBinOp "==" (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f")) (EFieldAccess (EVar "fn") "ffnName")))) (arm PWild () (EVar "False")))))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "allFloatLeaves") (EVar "e")) (ELam ((PVar "env") (PVar "leaf")) (EBinOp "||" (EApp (EApp (EVar "isSelfCall") (EVar "env")) (EVar "leaf")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "env")) (EVar "leaf")))))) (EVar "fn")))))
(DTypeSig false "allFloatLeaves" (TyFun (TyCon "Emit") (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyCon "FloatFn") (TyCon "Bool")))))
(DFunDef false "allFloatLeaves" ((PVar "e") (PVar "ok") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") PWild) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "allTailLeaves") (EVar "e")) (EVar "ok")) (EApp (EApp (EVar "paramLocals") (EVar "pats")) (EVar "kinds"))) (EVar "body")))) (EFieldAccess (EVar "fn") "ffnClauses")))))
(DTypeSig false "paramLocals" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "paramLocals" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EMatch (ETuple (EVar "p") (EApp (EVar "isRawF64") (EVar "k"))) (arm (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "True")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EVar "LTFloatU"))) (EApp (EApp (EVar "paramLocals") (EVar "ps")) (EVar "ks")))) (arm PWild () (EApp (EApp (EVar "patsLocals") (EListLit (EVar "p"))) (EApp (EApp (EVar "paramLocals") (EVar "ps")) (EVar "ks"))))))
(DFunDef false "paramLocals" ((PVar "pats") (PList)) (EApp (EApp (EVar "patsLocals") (EVar "pats")) (EVar "omEmpty")))
(DFunDef false "paramLocals" ((PList) PWild) (EVar "omEmpty"))
(DTypeSig false "settleParams" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "FloatStamp") (TyFun (TyCon "Int") (TyCon "Bool"))))) (TyFun (TyCon "RawKind") (TyFun (TyCon "RawKind") (TyFun (TyCon "FloatFn") (TyCon "Bool")))))))
(DFunDef false "settleParams" ((PVar "e") (PVar "wants") (PVar "from") (PVar "to") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") (PVar "ret")) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoLet false false (PVar "turned") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PTuple (PVar "stamp") (PVar "k"))) (EBinOp "&&" (EApp (EApp (EVar "sameRawKind") (EVar "k")) (EVar "from")) (EApp (EApp (EApp (EApp (EVar "wants") (EVar "e")) (EVar "fn")) (EVar "stamp")) (EVar "i"))))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "fn") "ffnParams")) (EVar "kinds")))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "identity")) (EVar "turned")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "turn") (PVar "k"))) (EIf (EVar "turn") (EVar "to") (EVar "k")))) (EApp (EApp (EVar "zip") (EVar "turned")) (EVar "kinds")))) (EVar "ret"))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "readsAsDouble" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "FloatStamp") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "readsAsDouble" (PWild PWild (PCon "NotFloat") PWild) (EVar "False"))
(DFunDef false "readsAsDouble" ((PVar "e") (PVar "fn") (PVar "stamp") (PVar "i")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PCon "PVar" (PVar "x") PWild PWild)) () (EFieldAccess (EApp (EApp (EApp (EApp (EVar "paramReads") (EVar "e")) (EVar "pats")) (EVar "body")) (EVar "x")) "asDouble")) (arm PWild () (EVar "False"))))) (EFieldAccess (EVar "fn") "ffnClauses")) (EBinOp "&&" (EApp (EVar "isStampedFloat") (EVar "stamp")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "recomputes") (EVar "e")) (EVar "fn")) (EVar "i")) (EVar "pats")) (EVar "body")))) (EFieldAccess (EVar "fn") "ffnClauses")))))
(DTypeSig false "recomputes" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "recomputes" ((PVar "e") (PVar "fn") (PVar "i") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "locals") (PVar "found") (PVar "node")) (EBinOp "||" (EVar "found") (EMatch (EApp (EVar "appParts") (EVar "node")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "locals"))) (EBinOp "==" (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f")) (EFieldAccess (EVar "fn") "ffnName"))) (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EFieldAccess (EVar "fn") "ffnArity"))) (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "omEmpty")) (EApp (EApp (EVar "nthArg") (EVar "args")) (EVar "i"))))) (arm PWild () (EVar "False")))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "omEmpty"))) (EVar "False")) (EVar "body")))
(DTypeSig false "nthArg" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyCon "CExpr"))))
(DFunDef false "nthArg" ((PVar "args") (PVar "i")) (EMatch (EApp (EApp (EVar "drop") (EVar "i")) (EVar "args")) (arm (PCons (PVar "a") PWild) () (EVar "a")) (arm (PList) () (EApp (EVar "CLit") (EVar "LUnit")))))
(DTypeSig false "readsAsWord" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "FloatStamp") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "readsAsWord" ((PVar "e") (PVar "fn") PWild (PVar "i")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PCon "PVar" (PVar "x") PWild PWild)) () (EBinOp ">" (EFieldAccess (EApp (EApp (EApp (EApp (EVar "paramReads") (EVar "e")) (EVar "pats")) (EVar "body")) (EVar "x")) "asWord") (ELit (LInt 0)))) (arm PWild () (EVar "False"))))) (EFieldAccess (EVar "fn") "ffnClauses")))
(DTypeSig false "paramReads" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "FloatReads"))))))
(DFunDef false "paramReads" ((PVar "e") (PVar "pats") (PVar "body") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "floatReads") (EApp (EApp (EVar "argDoubles") (EVar "e")) (EApp (EApp (EVar "patsLocals") (EVar "pats")) (EVar "omEmpty")))) (EVar "wholeBody")) (EVar "x")) (EVar "body")))
(DTypeSig false "wholeBody" (TyCon "Int"))
(DFunDef false "wholeBody" () (EVar "intMaxBound"))
(DTypeSig false "dropWordWorker" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Unit"))))
(DFunDef false "dropWordWorker" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") (PVar "ret")) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "isRawWord")) (EBinOp "::" (EVar "ret") (EVar "kinds"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "omDelete") (EFieldAccess (EVar "fn") "ffnName")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))) (ELit LUnit)))))
# MARK
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isTailCall" false))))
(DUse false (UseGroup ("backend" "float_reads") ((mem "FloatReads" false) (mem "floatReads" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "isCtor" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "isAnyExtern" false) (mem "isFfiExtern" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_exprs") ((mem "isTruncate32" false) (mem "u64Escapes" false) (mem "isW64RawKernel" false) (mem "floatComputes" false) (mem "argDoubles" false) (mem "scalarTagIsFloat" false) (mem "wordLocal" false) (mem "patsLocals" false) (mem "letLocals" false) (mem "stmtsLocals" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "letBinds" false) (mem "clauseArity" false) (mem "clausePairs" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "isKnownFn" false) (mem "canonFnName" false) (mem "sigLookup" false) (mem "rawWorkerReturning" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "withForeignRaw" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "stampRow" false) (mem "patStamp" false) (mem "nthPat" false) (mem "bindPatsStamps" false) (mem "typeOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "isLocal" false) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindOfStamp" false) (mem "isRawWord" false) (mem "isRawF64" false) (mem "sameRawKind" false) (mem "rawWorkerKey" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "isTrmcFn" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false) (mem "dispGroupOf" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "isRuntimeBoundHead" false) (mem "CBind" true) (mem "CClause" true) (mem "CArm" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "foldExprScoped" false) (mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "mapWithIndex" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "allList" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "collectFloatClosureFns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "collectFloatClosureFns" (PWild (PList)) (EListLit))
(DFunDef false "collectFloatClosureFns" ((PVar "e") (PCons (PCon "CBind" (PVar "name") (PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PList)) PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EApp (EVar "isFloatClosureBody") (EVar "e")) (EVar "pats")) (EVar "body")) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EVar "rest"))) (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EVar "rest"))))
(DFunDef false "collectFloatClosureFns" ((PVar "e") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EVar "rest")))
(DTypeSig false "isFloatClosureBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isFloatClosureBody" ((PVar "e") (PVar "pats") (PCon "CLam" (PVar "lpats") (PVar "lamBody"))) (EMatch (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "omEmpty")) (EBinOp "++" (EVar "pats") (EVar "lpats")))) (EVar "lamBody")) (arm (PCon "LTFloat") () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "isFloatClosureBody" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "rawWorkerOf" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "RawWorker"))))))
(DFunDef false "rawWorkerOf" ((PVar "e") (PVar "refine") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild (PVar "bid"))) (EBlock (DoLet false false (PVar "row") (EApp (EApp (EVar "stampRow") (EVar "e")) (EVar "bid"))) (DoExpr (EIf (EFieldAccess (EVar "row") "brSigned") (EBlock (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "ret") (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EFieldAccess (EVar "row") "brReturns"))) (DoLet false false (PVar "rk") (EApp (EVar "rawKindOfStamp") (EVar "ret"))) (DoLet false false (PVar "paramStamps") (EApp (EApp (EMethodRef "map") (EApp (EVar "patStamp") (EVar "e"))) (EVar "pats"))) (DoLet false false (PVar "declared") (EApp (EApp (EMethodRef "map") (EVar "rawKindOfStamp")) (EVar "paramStamps"))) (DoLet false false (PVar "ks") (EIf (EVar "refine") (EApp (EApp (EApp (EApp (EApp (EVar "refineU64Params") (EVar "e")) (EApp (EApp (EVar "sameRawKind") (EVar "rk")) (EVar "RawU64"))) (EVar "body")) (EVar "pats")) (EVar "declared")) (EVar "declared"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EVar "isRawWord") (EVar "k"))))) (EVar "ks")) (EApp (EVar "not") (EApp (EVar "isRawWord") (EVar "rk"))))) (EApp (EVar "allPVar") (EVar "pats"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "RTFloat")))) (EVar "paramStamps")))) (EBinOp "/=" (EVar "ret") (EVar "RTFloat"))) (EApp (EVar "isNone") (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EVar "isTrmcFn") (EFieldAccess (EVar "e") "trmc")) (EVar "name")))) (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EVar "refine")) (EApp (EVar "isRawWord") (EVar "rk"))) (EApp (EApp (EApp (EApp (EApp (EVar "rawRetOk") (EVar "e")) (EVar "name")) (EVar "pats")) (EVar "rk")) (EVar "body")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "RawWorker") (EVar "arity")) (EVar "ks")) (EVar "rk"))) (EVar "None")))) (EVar "None")))))
(DFunDef false "rawWorkerOf" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "collectRawWorkers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))))
(DFunDef false "collectRawWorkers" ((PVar "e") (PVar "binds")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "collectRawWorkersPass") (EVar "e")) (EVar "False")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "withForeignRaw") (EVar "e")) (EVar "first")))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EVar "first")))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refineRawWorkers") (EVar "e")) (EVar "candidates")) (EApp (EVar "rawWorkerKey") (EVar "first"))) (ELit (LInt 20))))))
(DTypeSig false "refineRawWorkers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))))))
(DFunDef false "refineRawWorkers" ((PVar "e") (PVar "binds") (PVar "prevKey0") (PVar "fuel0")) (ELetGroup ((lgb "go" (clause ((PVar "prevKey") (PVar "fuel")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "collectRawWorkersPass") (EVar "e")) (EVar "True")) (EVar "binds"))) (DoLet false false (PVar "key") (EApp (EVar "rawWorkerKey") (EVar "next"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "key") (EVar "prevKey")) (EBinOp "<=" (EVar "fuel") (ELit (LInt 0)))) (EVar "next") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "withForeignRaw") (EVar "e")) (EVar "next")))) (DoExpr (EApp (EApp (EVar "go") (EVar "key")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))))))))))) (EApp (EApp (EVar "go") (EVar "prevKey0")) (EVar "fuel0"))))
(DTypeSig false "rawRetOk" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "rawRetOk" ((PVar "e") (PVar "self") (PVar "pats") (PVar "k") (PVar "body")) (ELetGroup ((lgb "arity" (clause () (EApp (EVar "listLen") (EVar "pats")))) (lgb "ok" (clause ((PVar "env") (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild)) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EVar "False") (EIf (EBinOp "==" (EVar "name") (EVar "self")) (EBinOp "==" (EVar "n") (EVar "arity")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EVar "n")) (EVar "k"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "isW64RawKernel") (EVar "key")) (EVar "n")) (EBinOp "&&" (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EApp (EVar "isTruncate32") (EVar "key")))))))))))) (clause (PWild (PCon "CApp" PWild PWild PWild)) (EVar "False")) (clause (PWild PWild) (EVar "True")))) (EApp (EApp (EApp (EApp (EVar "allTailLeaves") (EVar "e")) (EVar "ok")) (EApp (EApp (EVar "patsLocals") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))
(DTypeSig false "allTailLeaves" (TyFun (TyCon "Emit") (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "allTailLeaves" ((PVar "e") (PVar "ok") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (clause ((PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "allList") (EApp (EVar "goArm") (EVar "env"))) (EVar "arms"))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "letLocals") (EVar "e")) (EVar "pat")) (EVar "e1")) (EVar "env"))) (EVar "e2")) (EApp (EApp (EVar "ok") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "wordLocal") (EApp (EVar "bindName") (EVar "b"))) (EVar "acc")))) (EVar "env")) (EVar "binds"))) (EVar "body"))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "stmtsLocals") (EVar "e")) (EVar "stmts")) (EVar "env"))) (EVar "last"))) (arm (PCon "None") () (EApp (EApp (EVar "ok") (EVar "env")) (EApp (EVar "CBlock") (EVar "stmts")))))) (clause ((PVar "env") (PVar "ex")) (EApp (EApp (EVar "ok") (EVar "env")) (EVar "ex")))) (lgb "goArm" (clause ((PVar "env") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "acc")))) (EApp (EApp (EVar "patsLocals") (EListLit (EVar "pat"))) (EVar "env"))) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards")))) (EVar "body"))) (clause (PWild (PCon "CArmAlt" PWild PWild PWild)) (EVar "True")))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ex0"))))
(DTypeSig false "collectRawWorkersPass" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "RawWorker"))))))
(DFunDef false "collectRawWorkersPass" ((PVar "e") (PVar "refine") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "omEmpty")) (clause ((PCons (PVar "b") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "rawWorkerOf") (EVar "e")) (EVar "refine")) (EVar "b")) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (EVar "w")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "refineU64Params" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyApp (TyCon "List") (TyCon "RawKind"))))))))
(DFunDef false "refineU64Params" ((PVar "e") (PVar "retRaw") (PVar "body") (PVar "pats0") (PVar "kinds0")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "ps")) (PCons (PCon "RawU64") (PVar "ks"))) (EBlock (DoLet false false (PVar "k") (EIf (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "retRaw")) (EVar "body")) (ELit (LInt 0))) (EVar "RawU64") (EVar "RawWord"))) (DoExpr (EBinOp "::" (EVar "k") (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")))))) (clause ((PCons PWild (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")))) (clause (PWild (PVar "ks")) (EVar "ks")))) (EApp (EApp (EVar "go") (EVar "pats0")) (EVar "kinds0"))))
(DData Private "FloatFn" () ((variant "FloatFn" (ConNamed (field "ffnName" (TyCon "String")) (field "ffnArity" (TyCon "Int")) (field "ffnClauses" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) (field "ffnParams" (TyApp (TyCon "List") (TyCon "FloatStamp"))) (field "ffnResult" (TyCon "FloatStamp"))))) ())
(DData Private "FloatStamp" () ((variant "StampedFloat" (ConPos)) (variant "Unstamped" (ConPos)) (variant "NotFloat" (ConPos))) ())
(DTypeSig false "floatFnOf" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "FloatFn")))))
(DFunDef false "floatFnOf" ((PVar "e") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "pairs") (EApp (EVar "clausePairs") (EVar "clauses"))) (DoLet false false (PTuple (PVar "ptys") (PVar "rty")) (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "ts") (PVar "r"))) () (ETuple (EVar "ts") (EVar "r"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "LTInt"))))) (DoLet false true (PVar "stamp") (ELam ((PVar "i")) (ELam ((PVar "ty")) (EIf (EApp (EApp (EVar "rawAt") (EVar "pairs")) (EVar "i")) (EApp (EVar "floatStamp") (EVar "ty")) (EVar "NotFloat"))))) (DoLet false false (PVar "params") (EApp (EApp (EVar "mapWithIndex") (EVar "stamp")) (EVar "ptys"))) (DoLet false false (PVar "stamps") (EBinOp "::" (EApp (EVar "floatStamp") (EVar "rty")) (EVar "params"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "isStampedFloat")) (EVar "stamps")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "isUnstamped")) (EVar "stamps")) (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "body"))) (EApp (EVar "usesFloat") (EVar "body")))) (EVar "pairs")))) (EApp (EVar "isNone") (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "pats") PWild)) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))) (EVar "pairs"))) (EApp (EVar "isNone") (EApp (EApp (EVar "dispGroupOf") (EUnOp "!" (EFieldAccess (EVar "e") "gDispGroups"))) (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EVar "isTrmcFn") (EFieldAccess (EVar "e") "trmc")) (EVar "name")))) (EApp (EVar "Some") (ERecordCreate "FloatFn" ((fa "ffnName" (EVar "name")) (fa "ffnArity" (EApp (EVar "clauseArity") (EVar "pairs"))) (fa "ffnClauses" (EVar "pairs")) (fa "ffnParams" (EVar "params")) (fa "ffnResult" (EApp (EVar "floatStamp") (EVar "rty")))))) (EVar "None")))))
(DTypeSig false "floatStamp" (TyFun (TyCon "LTy") (TyCon "FloatStamp")))
(DFunDef false "floatStamp" ((PCon "LTFloat")) (EVar "StampedFloat"))
(DFunDef false "floatStamp" ((PCon "LTNum")) (EVar "Unstamped"))
(DFunDef false "floatStamp" (PWild) (EVar "NotFloat"))
(DTypeSig false "isStampedFloat" (TyFun (TyCon "FloatStamp") (TyCon "Bool")))
(DFunDef false "isStampedFloat" ((PCon "StampedFloat")) (EVar "True"))
(DFunDef false "isStampedFloat" (PWild) (EVar "False"))
(DTypeSig false "isUnstamped" (TyFun (TyCon "FloatStamp") (TyCon "Bool")))
(DFunDef false "isUnstamped" ((PCon "Unstamped")) (EVar "True"))
(DFunDef false "isUnstamped" (PWild) (EVar "False"))
(DTypeSig false "usesFloat" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "usesFloat" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "found") (PVar "node")) (EBinOp "||" (EVar "found") (EMatch (EVar "node") (arm (PCon "CBinPrim" PWild PWild PWild (PVar "tag") PWild) () (EApp (EVar "scalarTagIsFloat") (EVar "tag"))) (arm (PCon "CUnOp" PWild PWild (PVar "tag") PWild) () (EApp (EVar "scalarTagIsFloat") (EVar "tag"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "body")))
(DTypeSig false "rawAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "rawAt" ((PVar "clauses") (PVar "i")) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "pats") PWild)) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PCon "PVar" PWild PWild PWild)) () (EVar "True")) (arm (PCon "Some" (PCon "PWild")) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "clauses")))
(DTypeSig true "collectFloatWorkers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "collectFloatWorkers" ((PVar "e") (PVar "binds")) (EBlock (DoLet false false (PVar "fns") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "floatFnOf") (EVar "e"))) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "startFloatWorker") (EVar "e"))) (EVar "fns"))) (DoExpr (EApp (EApp (EVar "settle") (ELam (PWild) (EApp (EApp (EVar "anyChange") (EApp (EVar "findFloats") (EVar "e"))) (EVar "fns")))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "settle") (ELam (PWild) (EApp (EApp (EVar "settleReturns") (EVar "e")) (EVar "fns")))) (ELam (PWild) (EApp (EApp (EDictApp "each") (EApp (EVar "returnWord") (EVar "e"))) (EVar "fns"))))) (DoExpr (EApp (EApp (EVar "settle") (ELam (PWild) (EApp (EApp (EVar "anyChange") (EApp (EVar "boxParams") (EVar "e"))) (EVar "fns")))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "dropWordWorker") (EVar "e"))) (EVar "fns")))))
(DTypeSig false "startFloatWorker" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Unit"))))
(DFunDef false "startFloatWorker" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PVar "ret") (EIf (EApp (EVar "isStampedFloat") (EFieldAccess (EVar "fn") "ffnResult")) (EVar "RawF64B") (EVar "RawWord"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "RawWord"))) (EFieldAccess (EVar "fn") "ffnParams"))) (EVar "ret")))))
(DTypeSig false "setFloatWorker" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyCon "RawKind") (TyCon "Unit"))))))
(DFunDef false "setFloatWorker" ((PVar "e") (PVar "fn") (PVar "kinds") (PVar "ret")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "fn") "ffnName")) (EApp (EApp (EApp (EVar "RawWorker") (EFieldAccess (EVar "fn") "ffnArity")) (EVar "kinds")) (EVar "ret"))) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))))
(DTypeSig false "findFloats" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "findFloats" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EApp (EApp (EApp (EVar "settleParams") (EVar "e")) (EVar "readsAsDouble")) (EVar "RawWord")) (EVar "RawF64")) (EVar "fn"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn")) (EFieldAccess (EVar "fn") "ffnResult")) (arm (PTuple (PTuple (PVar "kinds") (PCon "RawWord")) (PCon "Unstamped")) ((GBool (EApp (EApp (EVar "computesResult") (EVar "e")) (EVar "fn")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EVar "kinds")) (EVar "RawF64B"))) (DoExpr (EVar "True")))) (arm PWild () (EVar "params"))))))
(DTypeSig false "floatWorkerNow" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyTuple (TyApp (TyCon "List") (TyCon "RawKind")) (TyCon "RawKind")))))
(DFunDef false "floatWorkerNow" ((PVar "e") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "fn") "ffnName")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers"))) (arm (PCon "Some" (PCon "RawWorker" PWild (PVar "kinds") (PVar "ret"))) () (ETuple (EVar "kinds") (EVar "ret"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "RawWord")))))
(DTypeSig false "settle" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "settle" ((PVar "pass") (PVar "giveUp")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (EApp (EVar "giveUp") (ELit LUnit))) (clause ((PVar "fuel")) (EIf (EApp (EVar "pass") (ELit LUnit)) (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 20)))))
(DTypeSig false "returnWord" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Unit"))))
(DFunDef false "returnWord" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") PWild) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EVar "kinds")) (EVar "RawWord")))))
(DTypeSig false "boxParams" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "boxParams" ((PVar "e") (PVar "fn")) (EApp (EApp (EApp (EApp (EApp (EVar "settleParams") (EVar "e")) (EVar "readsAsWord")) (EVar "RawF64")) (EVar "RawF64B")) (EVar "fn")))
(DTypeSig false "anyChange" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "anyChange" ((PVar "f") (PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "changed") (PVar "x")) (EBinOp "||" (EApp (EVar "f") (EVar "x")) (EVar "changed")))) (EVar "False")) (EVar "xs")))
(DTypeSig false "settleReturns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "FloatFn")) (TyCon "Bool"))))
(DFunDef false "settleReturns" ((PVar "e") (PVar "fns")) (EBlock (DoLet false true (PVar "demote") (ELam ((PVar "fn")) (EMatch (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn")) (arm (PTuple PWild (PCon "RawF64B")) ((GBool (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "floatRetOk") (EVar "e")) (EVar "fn")) (EApp (EApp (EVar "computesResult") (EVar "e")) (EVar "fn")))))) (EBlock (DoExpr (EApp (EApp (EVar "returnWord") (EVar "e")) (EVar "fn"))) (DoExpr (EVar "True")))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "backward") (EApp (EApp (EVar "anyChange") (EVar "demote")) (EApp (EVar "reverseL") (EVar "fns")))) (DoLet false false (PVar "forward") (EApp (EApp (EVar "anyChange") (EVar "demote")) (EVar "fns"))) (DoExpr (EBinOp "||" (EVar "backward") (EVar "forward")))))
(DTypeSig false "floatRetOk" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "floatRetOk" ((PVar "e") (PVar "fn")) (EApp (EApp (EApp (EVar "allFloatLeaves") (EVar "e")) (ELam ((PVar "env") (PVar "leaf")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isTailCall") (EVar "leaf"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "transfers") (EVar "e")) (EVar "env")) (EVar "leaf")))))) (EVar "fn")))
(DTypeSig false "transfers" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "transfers" ((PVar "e") (PVar "env") (PVar "leaf")) (EMatch (EApp (EVar "appParts") (EVar "leaf")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) () (EIf (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EVar "isRuntimeBoundHead") (EVar "f"))) (EVar "True") (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "f")) (EApp (EApp (EVar "isFfiExtern") (EVar "e")) (EVar "f"))) (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "f"))) (EVar "False") (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "listLen") (EVar "args"))) (EVar "RawF64B")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "computesResult" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Bool"))))
(DFunDef false "computesResult" ((PVar "e") (PVar "fn")) (ELetGroup ((lgb "isSelfCall" (clause ((PVar "env") (PVar "leaf")) (EMatch (EApp (EVar "appParts") (EVar "leaf")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f"))) (EBinOp "==" (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f")) (EFieldAccess (EVar "fn") "ffnName")))) (arm PWild () (EVar "False")))))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "allFloatLeaves") (EVar "e")) (ELam ((PVar "env") (PVar "leaf")) (EBinOp "||" (EApp (EApp (EVar "isSelfCall") (EVar "env")) (EVar "leaf")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "env")) (EVar "leaf")))))) (EVar "fn")))))
(DTypeSig false "allFloatLeaves" (TyFun (TyCon "Emit") (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyCon "FloatFn") (TyCon "Bool")))))
(DFunDef false "allFloatLeaves" ((PVar "e") (PVar "ok") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") PWild) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "allTailLeaves") (EVar "e")) (EVar "ok")) (EApp (EApp (EVar "paramLocals") (EVar "pats")) (EVar "kinds"))) (EVar "body")))) (EFieldAccess (EVar "fn") "ffnClauses")))))
(DTypeSig false "paramLocals" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "paramLocals" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EMatch (ETuple (EVar "p") (EApp (EVar "isRawF64") (EVar "k"))) (arm (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "True")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EVar "LTFloatU"))) (EApp (EApp (EVar "paramLocals") (EVar "ps")) (EVar "ks")))) (arm PWild () (EApp (EApp (EVar "patsLocals") (EListLit (EVar "p"))) (EApp (EApp (EVar "paramLocals") (EVar "ps")) (EVar "ks"))))))
(DFunDef false "paramLocals" ((PVar "pats") (PList)) (EApp (EApp (EVar "patsLocals") (EVar "pats")) (EVar "omEmpty")))
(DFunDef false "paramLocals" ((PList) PWild) (EVar "omEmpty"))
(DTypeSig false "settleParams" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "FloatStamp") (TyFun (TyCon "Int") (TyCon "Bool"))))) (TyFun (TyCon "RawKind") (TyFun (TyCon "RawKind") (TyFun (TyCon "FloatFn") (TyCon "Bool")))))))
(DFunDef false "settleParams" ((PVar "e") (PVar "wants") (PVar "from") (PVar "to") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") (PVar "ret")) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoLet false false (PVar "turned") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PTuple (PVar "stamp") (PVar "k"))) (EBinOp "&&" (EApp (EApp (EVar "sameRawKind") (EVar "k")) (EVar "from")) (EApp (EApp (EApp (EApp (EVar "wants") (EVar "e")) (EVar "fn")) (EVar "stamp")) (EVar "i"))))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "fn") "ffnParams")) (EVar "kinds")))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "identity")) (EVar "turned")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "setFloatWorker") (EVar "e")) (EVar "fn")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "turn") (PVar "k"))) (EIf (EVar "turn") (EVar "to") (EVar "k")))) (EApp (EApp (EVar "zip") (EVar "turned")) (EVar "kinds")))) (EVar "ret"))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "readsAsDouble" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "FloatStamp") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "readsAsDouble" (PWild PWild (PCon "NotFloat") PWild) (EVar "False"))
(DFunDef false "readsAsDouble" ((PVar "e") (PVar "fn") (PVar "stamp") (PVar "i")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PCon "PVar" (PVar "x") PWild PWild)) () (EFieldAccess (EApp (EApp (EApp (EApp (EVar "paramReads") (EVar "e")) (EVar "pats")) (EVar "body")) (EVar "x")) "asDouble")) (arm PWild () (EVar "False"))))) (EFieldAccess (EVar "fn") "ffnClauses")) (EBinOp "&&" (EApp (EVar "isStampedFloat") (EVar "stamp")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "recomputes") (EVar "e")) (EVar "fn")) (EVar "i")) (EVar "pats")) (EVar "body")))) (EFieldAccess (EVar "fn") "ffnClauses")))))
(DTypeSig false "recomputes" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "recomputes" ((PVar "e") (PVar "fn") (PVar "i") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "locals") (PVar "found") (PVar "node")) (EBinOp "||" (EVar "found") (EMatch (EApp (EVar "appParts") (EVar "node")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "locals"))) (EBinOp "==" (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f")) (EFieldAccess (EVar "fn") "ffnName"))) (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EFieldAccess (EVar "fn") "ffnArity"))) (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "omEmpty")) (EApp (EApp (EVar "nthArg") (EVar "args")) (EVar "i"))))) (arm PWild () (EVar "False")))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "omEmpty"))) (EVar "False")) (EVar "body")))
(DTypeSig false "nthArg" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyCon "CExpr"))))
(DFunDef false "nthArg" ((PVar "args") (PVar "i")) (EMatch (EApp (EApp (EVar "drop") (EVar "i")) (EVar "args")) (arm (PCons (PVar "a") PWild) () (EVar "a")) (arm (PList) () (EApp (EVar "CLit") (EVar "LUnit")))))
(DTypeSig false "readsAsWord" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyFun (TyCon "FloatStamp") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "readsAsWord" ((PVar "e") (PVar "fn") PWild (PVar "i")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PCon "PVar" (PVar "x") PWild PWild)) () (EBinOp ">" (EFieldAccess (EApp (EApp (EApp (EApp (EVar "paramReads") (EVar "e")) (EVar "pats")) (EVar "body")) (EVar "x")) "asWord") (ELit (LInt 0)))) (arm PWild () (EVar "False"))))) (EFieldAccess (EVar "fn") "ffnClauses")))
(DTypeSig false "paramReads" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "FloatReads"))))))
(DFunDef false "paramReads" ((PVar "e") (PVar "pats") (PVar "body") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "floatReads") (EApp (EApp (EVar "argDoubles") (EVar "e")) (EApp (EApp (EVar "patsLocals") (EVar "pats")) (EVar "omEmpty")))) (EVar "wholeBody")) (EVar "x")) (EVar "body")))
(DTypeSig false "wholeBody" (TyCon "Int"))
(DFunDef false "wholeBody" () (EVar "intMaxBound"))
(DTypeSig false "dropWordWorker" (TyFun (TyCon "Emit") (TyFun (TyCon "FloatFn") (TyCon "Unit"))))
(DFunDef false "dropWordWorker" ((PVar "e") (PVar "fn")) (EBlock (DoLet false false (PTuple (PVar "kinds") (PVar "ret")) (EApp (EApp (EVar "floatWorkerNow") (EVar "e")) (EVar "fn"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "isRawWord")) (EBinOp "::" (EVar "ret") (EVar "kinds"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "omDelete") (EFieldAccess (EVar "fn") "ffnName")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))) (ELit LUnit)))))
