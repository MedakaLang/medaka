# META
source_lines=463
stages=DESUGAR,MARK
# SOURCE
-- The locals a function body declares: those of its binders, and the scratch locals
-- its instructions use at each depth.

import frontend.route.{routeCount, sharedRoutes}
import backend.wasm_symbol_names as WN
import backend.wasm_repr.{LocalSlot(..), WasmRepr(..), physicalType, slotIndex}
import backend.wasm_core_shapes.{exprHasFallthrough}
import backend.wasm_scope.{Env, EnvRef(..), envLookup}
import backend.trmc_analysis.{flattenApp}
import ir.core_walk.{armChildren, bindName, patBinders}
import frontend.ast.{BinderId(..), Pat(..), Route(..)}
import ir.core_ir.{
  CArm(..), CBind(..), CClause(..), CExpr(..), CField(..), CGuard(..),
  CStmt(..), CTBranch(..), CTree(..), MethodEvidence(..), receiverEvidence,
  runtimeBoundKind
}
import list.{range}
import map.{values}
import types.runtime_types.{binderOrdinal}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup, omSize
}
import support.util.{contains, joinWith, maxI, reverseL}
import backend.wasm_emit_lines.{gname, syntheticLocalName}
import backend.wasm_emit_params.{
  WParam(..), allPlainParams, synthWParams, wParamId
}
import backend.wasm_emit_state.{WasmEmit(..)}
import backend.wasm_emit_prog.{
  FnCtx(..), Prog(..), progEmit, progFnCtx, rawProgramW
}

-- A declared bound's grant, thunk body and kind (`runtimeBoundKind`): the type
-- checker writes `$withFileReadBound grant (_ => body)` around the body of a
-- binding whose row is closed and names a narrow file, program or network authority.  The
-- body is emitted inline, in the enclosing function, between entering and leaving
-- a host bound frame (`emitAppRef`, `emitAppTail`).  This target starts no
-- program, so an `Exec` bound is its body alone.
export
fileBoundW : CExpr -> Option (CExpr, CExpr, Int)
fileBoundW app = match flattenApp app []
  (CVar name _, [g, CLam [PWild] b]) =>
    map (kind => (g, b, kind)) (runtimeBoundKind name)
  _ => None
export
cFieldExpr : CField -> CExpr
cFieldExpr (CField _ _ e) = e

-- The key of a scalar-mode local slot: the binder's ordinal and its name.  Each
-- inlined copy of one callee keeps the callee's binder ids under names of its
-- own, so the ordinal alone would let a later copy take over the slot of a copy
-- whose binder is still live.
rawSlotKeyW : String -> String -> String
rawSlotKeyW ord name = "\{ord} \{name}"

export
localTargetW : Prog -> Env -> String -> String
localTargetW prog env name =
  if rawProgramW prog then match envLookup name env
    LocalBinder ord =>
      match omLookup (rawSlotKeyW ord name) (progFnCtx prog).localSlots.value
        Some slot => intToString (slotIndex slot)
        None => panic ("wasm: missing numeric local for binder " ++ ord)
    _ => panic ("wasm: missing scoped binder for local " ++ name)
  else match envLookup name env
    LocalSynthetic i => "$" ++ wParamId (ParamPosition i)
    _ => "$" ++ gname name

export
mintLocalW : Prog -> String -> BinderId -> Unit
mintLocalW prog name bid =
  if rawProgramW prog then
    let ctx = progFnCtx prog
    let key = rawSlotKeyW (intToString (binderOrdinal bid)) name
    let index = ctx.nextLocal.value
    ctx.nextLocal := index + 1
    ctx.localSlots := omInsert key (LocalSlot index WInt63) ctx.localSlots.value
    ctx.localTypes := WInt63 :: ctx.localTypes.value

export
installRawParamsW : Prog -> Int -> List Pat -> Unit
installRawParamsW prog index [] = (progFnCtx prog).nextLocal := index
installRawParamsW prog index (pat :: rest) =
  let ctx = progFnCtx prog
  let _ = match pat
    PVar x _ bid =>
      ctx.localSlots :=
        omInsert
          (rawSlotKeyW (intToString (binderOrdinal bid)) x)
          (LocalSlot index WInt63)
          ctx.localSlots.value
    _ => ()
  installRawParamsW prog (index + 1) rest

export
numericDeclsW : Prog -> List String
numericDeclsW prog =
  map
    (repr => "  (local " ++ physicalType repr ++ ")")
    (reverseL (progFnCtx prog).localTypes.value)

export
rawScratchW : Prog -> List String
rawScratchW prog =
  if rawProgramW prog && (progEmit prog).useDivGuard.value then
    ["  (local \{syntheticLocalName WN.WScalarDivr 0} i64)"]
  else
    []

-- wasm param names for a clause group.  A single clause whose params are all plain and
-- whose body has no guard fallthrough takes the fast path (`emitClausesW` and the
-- TRMC loop): a PVar param is named by its source variable, so the body reads the wasm
-- param directly and no `local.get $__wparg<i>; local.set $x` copy is emitted.  The
-- source name is kept only when it is not `__`-prefixed (scratch locals), is bound once
-- in the head, and is not bound again by a local of the body (a shadowing binder would
-- otherwise share the param's own wasm local).  Every other param keeps its positional
-- `__wparg<i>` name (a PWild, a shadowed name, or any param of a multi-clause group).
export
clauseParamNames : List CClause -> Int -> List WParam
clauseParamNames [CClause pats body] arity =
  if allPlainParams pats && not (exprHasFallthrough body) then
    headParamNames pats (collectExprLocals body) 0
  else
    synthWParams arity
clauseParamNames _ arity = synthWParams arity

headParamNames : List Pat -> List String -> Int -> List WParam
headParamNames [] _ _ = []
headParamNames (p :: ps) inner i =
  let chosen = match p
    PVar x _ _ => if contains x inner then ParamPosition i else WSource x
    _ => ParamPosition i
  chosen :: headParamNames ps inner (i + 1)

-- all locals a clause group needs: every clause's param-bound vars + body locals.
export
clauseLocals : List CClause -> List String
clauseLocals clauses = flatMap oneClauseLocals clauses

oneClauseLocals : CClause -> List String
oneClauseLocals (CClause pats body) =
  flatMap patBinders pats ++ collectExprLocals body

export
localDeclRef : String -> String
localDeclRef l = "(local $" ++ gname l ++ " (ref eq))"

-- the local a projected super dictionary is dispatched through
export
projLocalName : Route -> List Int -> String
projLocalName (RDict d) path = "\{d}$p\{projPathWord path}"
projLocalName (RDictFwd d) path = "\{d}$p\{projPathWord path}"
projLocalName (RProj r p) path = projLocalName r (p ++ path)
projLocalName _ path = "$proj$p\{projPathWord path}"

projPathWord : List Int -> String
projPathWord path = joinWith "_" (map intToString path)

-- The local the [i]-th open dictionary a site holds more than once is kept in.  A
-- site reads its locals before it evaluates an argument, so two sites use the same.
export
dictLocalName : Int -> String
dictLocalName i = "$ev$\{intToString i}"

-- Enough of those locals for a site of [routes]: closed dictionaries take none.
dictLocalNames : List Route -> List String
dictLocalNames routes =
  map dictLocalName (range 0 (routeCount (sharedRoutes routes)))

-- the let-bound locals inside a binding's (single, nullary) clause body.
export
collectBindLocals : CBind -> List String
collectBindLocals (CBind _ [CClause _ body] _ _) = collectExprLocals body
collectBindLocals _ = []

-- The names a body binds, by `let` and by pattern.  A Wasm function declares its locals
-- in its header.
export
collectExprLocals : CExpr -> List String
collectExprLocals (CLet _ (PVar x _ _) e1 e2) =
  x :: collectExprLocals e1 ++ collectExprLocals e2
collectExprLocals (CLet _ pat e1 e2) =
  patBinders pat ++ (collectExprLocals e1 ++ collectExprLocals e2)
collectExprLocals (CBinPrim _ l r _ _) =
  collectExprLocals l ++ collectExprLocals r
collectExprLocals (CUnOp _ x _ _) = collectExprLocals x
collectExprLocals (CIf c t f) =
  collectExprLocals c ++ collectExprLocals t ++ collectExprLocals f
collectExprLocals (app@(CApp f args _)) = match fileBoundW app
  Some (g, body, _) => collectExprLocals g ++ collectExprLocals body
  None => collectExprLocals f ++ flatMap collectExprLocals args
collectExprLocals (CTuple items) = flatMap collectExprLocals items
collectExprLocals (CList items) = flatMap collectExprLocals items
collectExprLocals (CArray items) = flatMap collectExprLocals items
collectExprLocals (CRecord _ fields) = flatMap collectFieldLocals fields
collectExprLocals (CFieldAccess base _ _ _) = collectExprLocals base
collectExprLocals (CRecordUpdate _ base fields) =
  collectExprLocals base ++ flatMap collectFieldLocals fields
collectExprLocals (CVariantUpdate _ base fields) =
  collectExprLocals base ++ flatMap collectFieldLocals fields
collectExprLocals (CRangeList lo hi _) =
  collectExprLocals lo ++ collectExprLocals hi
collectExprLocals (CRangeArray lo hi _) =
  collectExprLocals lo ++ collectExprLocals hi
collectExprLocals (CBlock stmts) = flatMap collectStmtLocals stmts
collectExprLocals (CDecision scrut arms _) =
  collectExprLocals scrut ++ flatMap collectArmLocals arms
collectExprLocals (CMatch scrut arms) =
  collectExprLocals scrut ++ flatMap collectArmLocals arms
-- The members are locals here, and so is what the value of a member without parameters
-- binds, since that is emitted in line.  A member with parameters is a function of its
-- own, which declares what it binds.
collectExprLocals (CLetGroup binds body) =
  map bindName binds
    ++ flatMap collectLgValLocals binds
    ++ collectExprLocals body
-- a method dispatched on a projected super dictionary reads it through a local
collectExprLocals (CMethod _ (ev@(MethodEvidence _ _ (RProj r path) _ _))) =
  projLocalName r path :: dictLocalNames (receiverEvidence ev :: ev.meContext)
-- an open dictionary the site holds twice is read from a local
collectExprLocals (CMethod _ ev) =
  dictLocalNames (receiverEvidence ev :: ev.meContext)
collectExprLocals (CDict _ routes) = dictLocalNames routes
collectExprLocals (CStatic e) = collectExprLocals e
collectExprLocals (CLit _ | CVar _ _ | CLam _ _) = []

collectFieldLocals : CField -> List String
collectFieldLocals (CField _ _ value) = collectExprLocals value

collectLgValLocals : CBind -> List String
collectLgValLocals (CBind _ [CClause [] rhs] _ _) = collectExprLocals rhs
collectLgValLocals _ = []

collectStmtLocals : CStmt -> List String
collectStmtLocals (CSExpr ex) = collectExprLocals ex
collectStmtLocals (CSLet _ (PVar x _ _) ex) = x :: collectExprLocals ex
collectStmtLocals (CSLet _ pat ex) = patBinders pat ++ collectExprLocals ex
collectStmtLocals (CSAssign _ ex) = collectExprLocals ex

-- Scratch locals: the counters, arrays and accumulators of code that needs more than the
-- operand stack, one a kind and nesting depth.  A function declares only those its body
-- named, because a local takes stack in every frame of its function on some engines,
-- and declaring all of them overflows deep recursion that is legitimate.

-- the scratch local of this family at [depth], recorded as used by this function
export
scratchLocal : Prog -> WN.WasmGeneratedFamily -> Int -> String
scratchLocal prog family depth =
  let name = WN.wasmName (WN.WSyntheticLocal family depth)
  let ctx = progFnCtx prog
  ctx.scratchUsed := omInsert name depth !ctx.scratchUsed
  "$" ++ name

-- the declarations of the scratch locals the body emitted with [prog] named
export
scratchLocalDecls : Prog -> List String
scratchLocalDecls prog =
  let used = (progFnCtx prog).scratchUsed.value
  if omSize used == 0 then
    []
  else
    flatMap
      (d => scratchLocalsAtDepth used d)
      (range 0 (1 + foldMaxI (values used)))

scratchLocalsAtDepth : OrdMap Int -> Int -> List String
scratchLocalsAtDepth used d =
  flatMap
    ((family, ty) =>
      let name = WN.wasmName (WN.WSyntheticLocal family d)
      if omHasKey name used then ["(local $\{name} \{ty})"] else [])
    scratchLocalKinds

-- the divisor-guard scratch local of a concrete `/`/`%` at depth `d`.
export
divrLocal : Prog -> Int -> String
divrLocal prog d = scratchLocal prog WN.W7Divr d

-- every family of scratch local and its type, in the order they are declared
scratchLocalKinds : List (WN.WasmGeneratedFamily, String)
scratchLocalKinds = [
  -- the scrutinee or focus a match stashes at its nesting depth, and the value of
  -- a pattern guard.
  (WN.WScratch, "(ref eq)"),
  (WN.WGuard, "(ref eq)"),
  (WN.W7Rlacc, "(ref eq)"),
  (WN.W7Rli, "i64"),
  (WN.W7Rllo, "i64"),
  (WN.W7Raarr, "(ref null $arr)"),
  (WN.W7Rai, "i32"),
  (WN.W7Ralo, "i64"),
  (WN.W7Racnt, "i64"),
  (WN.W7Ixarr, "(ref null $arr)"),
  (WN.W7Ixi, "i32"),
  (WN.W7Slsrc, "(ref null $arr)"),
  (WN.W7Sldst, "(ref null $arr)"),
  (WN.W7Sllo, "i32"),
  (WN.W7Sllen, "i32"),
  -- an array or byte-block extern's (`wasm_emit_extern_arrays.mdk`)
  (WN.W7Aexi, "i32"),
  (WN.W7Aexn, "i32"),
  (WN.W7Aexarr, "(ref null $arr)"),
  (WN.W7Aexlst, "(ref eq)"),
  (WN.W7Aexf, "(ref eq)"),
  (WN.W7Aexv, "(ref eq)"),
  (WN.W7Aexbits, "i64"),
  -- the record/variant update base (emitUpdateCopy).
  (WN.W7Rub, "(ref eq)"),
  -- the argument array of an application whose head runs after it (emitLateHeadApp).
  (WN.W7Oargs, "(ref null $argarr)"),
  -- the divisor of an Int's `/` or `%`, tested before the division
  (WN.W7Divr, "i64"),
  (WN.WTrapOperand, "(ref eq)"),
]

-- an arm contributes its pattern's bound vars + its body's locals + guard locals.
collectArmLocals : CArm -> List String
collectArmLocals (CArm pat guards body) =
  patBinders pat ++ flatMap collectGuardLocals guards ++ collectExprLocals body
collectArmLocals (CArmAlt pat guards _) =
  patBinders pat ++ flatMap collectGuardLocals guards

collectGuardLocals : CGuard -> List String
collectGuardLocals (CGBool g) = collectExprLocals g
-- The guard stash local is the slot emitGuardChainRef evaluates the RHS into before
-- refutably matching `p` against it — declared here so it rides the normal body-local
-- path (`dedup` collapses the repeats when a function has several such guards).
collectGuardLocals (CGBind p e) = patBinders p ++ collectExprLocals e

-- a CDecision/CTSwitch at nesting depth d stashes its value into `$__rf<d>`:
-- emitDecisionRef at depth d uses local d and emits its tree at d+1, and
-- `emitConSwitchW` at depth d uses local d and emits its subtrees at d+1.  A
-- destructuring `let` stashes above every local its right side uses, which
-- `maxIndexAt` answers.

-- the highest scratch-local index used emitting `e` at depth `d`.  Returns d-1 as a
-- "nothing used here" sentinel (so `+1` gives d, i.e. no extra slot).
export
maxIndexAt : CExpr -> Int -> Int
maxIndexAt (CDecision scrut arms tree) d =
  let scrutI = maxIndexAt scrut d
  let treeI = maxIndexTree tree (d + 1)
  let armDepth = d + 1 + treeSwitchNesting tree
  let armsI = foldMaxI (map (a => maxIndexAtArm a armDepth) arms)
  maxI d (maxI scrutI (maxI treeI armsI))
maxIndexAt (CMatch scrut arms) d =
  let scrutI = maxIndexAt scrut d
  let armsI = foldMaxI (map (a => maxIndexAtArm a (d + 1)) arms)
  maxI d (maxI scrutI armsI)
maxIndexAt (CIf c t f) d =
  maxI (maxIndexAt c d) (maxI (maxIndexAt t d) (maxIndexAt f d))
maxIndexAt (CLet _ pat a b) d =
  maxI (letStashIndex pat a d) (maxI (maxIndexAt a d) (maxIndexAt b d))
-- a `/` or `%` stashes its divisor in `$__divr<d>` (emitDivZeroGuard), so like the
-- four nodes below it counts `d` even over leaf operands.
maxIndexAt (CBinPrim op a b _ _) d =
  let sub = maxI (maxIndexAt a d) (maxIndexAt b d)
  if op == "/" || op == "%" then maxI d sub else sub
maxIndexAt (CUnOp _ a _ _) d = maxIndexAt a d
maxIndexAt (app@(CApp f args _)) d = match fileBoundW app
  Some (g, body, _) => maxI (maxIndexAt g d) (maxIndexAt body d)
  None => foldMaxI (maxIndexAt f d :: map (a => maxIndexAt a d) args)
maxIndexAt (CBlock stmts) d = foldMaxI (map (s => maxIndexAtStmt s d) stmts)
-- a let-group's BODY and the rhs of a nullary VALUE member are emitted at this same
-- depth `d` at the use site; function members are lifted and have their own locals.
maxIndexAt (CLetGroup binds body) d =
  foldMaxI (maxIndexAt body d :: map (b => maxIndexAtLgVal b d) binds)
-- compound value nodes emit their sub-expressions at depth `d` (no own stash slot);
-- descend so a scratch-using element (e.g. array index/slice, a nested match) is counted.
maxIndexAt (CTuple es) d = foldMaxI (map (x => maxIndexAt x d) es)
maxIndexAt (CList es) d = foldMaxI (map (x => maxIndexAt x d) es)
maxIndexAt (CArray es) d = foldMaxI (map (x => maxIndexAt x d) es)
maxIndexAt (CRecord _ fields) d =
  foldMaxI (map (x => maxIndexAt (cFieldExpr x) d) fields)
-- CRecordUpdate/CVariantUpdate stash the base in $__rub<d> at their own emit site
-- and emit their override exprs at d+1 (emitUpdateCopy).
maxIndexAt (CRecordUpdate _ b fields) d =
  maxI
    d
    (maxI
      (maxIndexAt b d)
      (foldMaxI (map (x => maxIndexAt (cFieldExpr x) (d + 1)) fields)))
maxIndexAt (CVariantUpdate _ b fields) d =
  maxI
    d
    (maxI
      (maxIndexAt b d)
      (foldMaxI (map (x => maxIndexAt (cFieldExpr x) (d + 1)) fields)))
maxIndexAt (CFieldAccess e1 _ _ _) d = maxIndexAt e1 d
-- These four nodes each allocate depth-`d` scratch locals ($__rl*/$__ra*/$__ix*/
-- $__sl* at suffix `d`) at their OWN emit site, so they must contribute `d` even
-- when their subexpressions are leaves (which report d-1).
maxIndexAt (CRangeList lo hi _) d =
  maxI d (maxI (maxIndexAt lo d) (maxIndexAt hi d))
maxIndexAt (CRangeArray lo hi _) d =
  maxI d (maxI (maxIndexAt lo d) (maxIndexAt hi d))
maxIndexAt (CStatic e) d = maxIndexAt e d
maxIndexAt _ d = d - 1

-- an arm's guards are emitted inside the tree, no deeper than its body.
maxIndexAtArm : CArm -> Int -> Int
maxIndexAtArm arm d = foldMaxI (map (e => maxIndexAt e d) (armChildren arm))

-- the deepest switch nesting in a tree (each CTSwitch increments the emit depth by
-- 1 for its subtrees; an arm body at a leaf is emitted at decision-depth + this).
-- A constructor switch emits its default subtree inside the same tower as its
-- branches, one level deeper (`emitConSwitchW`); a literal switch emits
-- both at its own depth, so counting the default one level deeper covers both.
treeSwitchNesting : CTree -> Int
treeSwitchNesting (CTFail _) = 0
treeSwitchNesting (CTLeaf _) = 0
treeSwitchNesting (CTGuard _ fail) = treeSwitchNesting fail
treeSwitchNesting (CTDrop sub) = treeSwitchNesting sub
treeSwitchNesting (CTSwitch branches dft) =
  let bd = foldMaxI (map (b => treeSwitchNesting (branchSub b)) branches)
  1 + maxI bd (treeSwitchNesting dft)

-- the depth of a group's value binding, which is evaluated in place; a function of the
-- group is lifted and uses none
maxIndexAtLgVal : CBind -> Int -> Int
maxIndexAtLgVal (CBind _ [CClause [] rhs] _ _) d = maxIndexAt rhs d
maxIndexAtLgVal _ d = d - 1

maxIndexAtStmt : CStmt -> Int -> Int
maxIndexAtStmt (CSExpr e) d = maxIndexAt e d
maxIndexAtStmt (CSLet _ pat e) d = maxI (letStashIndex pat e d) (maxIndexAt e d)
maxIndexAtStmt (CSAssign _ e) d = maxIndexAt e d

-- the scratch-local index a let/block-let with `pat` against RHS `e` (emitted at
-- depth d) needs to stash its RHS, or d-1 (no stash) for a PVar/PWild bind which
-- needs no scratch.  An irrefutable destructure stashes the RHS one slot ABOVE
-- whatever the RHS itself uses, so the stash never collides with the RHS's own
-- scratch and is live only while the sub-patterns extract their fields.
letStashIndex : Pat -> CExpr -> Int -> Int
letStashIndex (PVar _ _ _) _ d = d - 1
letStashIndex PWild _ d = d - 1
letStashIndex _ e d = maxIndexAt e d + 1

-- the highest scratch index used emitting a decision tree at depth d (a CTSwitch
-- stashes the focus at index d and recurses subtrees, the default included, at d+1;
-- leaves/guards emit guards and arm bodies at the same depth, accounted by the arm
-- walk above).
maxIndexTree : CTree -> Int -> Int
maxIndexTree (CTFail _) d = d - 1
maxIndexTree (CTLeaf _) d = d - 1
maxIndexTree (CTGuard _ fail) d = maxIndexTree fail d
maxIndexTree (CTDrop sub) d = maxIndexTree sub d
maxIndexTree (CTSwitch branches dft) d =
  let bd = foldMaxI (map (b => maxIndexTree (branchSub b) (d + 1)) branches)
  maxI d (maxI bd (maxIndexTree dft (d + 1)))

branchSub : CTBranch -> CTree
branchSub (CTBranch _ sub) = sub

foldMaxI : List Int -> Int
foldMaxI [] = 0
foldMaxI (x :: xs) = maxI x (foldMaxI xs)

export
notIn : List String -> String -> Bool
notIn xs =
  let names = omFromNames xs omEmpty
  x => not (omHasKey x names)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "routeCount" false) (mem "sharedRoutes" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "LocalSlot" true) (mem "WasmRepr" true) (mem "physicalType" false) (mem "slotIndex" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "exprHasFallthrough" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "EnvRef" true) (mem "envLookup" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "armChildren" false) (mem "bindName" false) (mem "patBinders" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "MethodEvidence" true) (mem "receiverEvidence" false) (mem "runtimeBoundKind" false))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("map") ((mem "values" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "binderOrdinal" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinWith" false) (mem "maxI" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "syntheticLocalName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "allPlainParams" false) (mem "synthWParams" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false) (mem "rawProgramW" false))))
(DTypeSig true "fileBoundW" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "fileBoundW" ((PVar "app")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "name") PWild) (PList (PVar "g") (PCon "CLam" (PList (PCon "PWild")) (PVar "b")))) () (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EVar "g") (EVar "b") (EVar "kind")))) (EApp (EVar "runtimeBoundKind") (EVar "name")))) (arm PWild () (EVar "None"))))
(DTypeSig true "cFieldExpr" (TyFun (TyCon "CField") (TyCon "CExpr")))
(DFunDef false "cFieldExpr" ((PCon "CField" PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "rawSlotKeyW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rawSlotKeyW" ((PVar "ord") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ord"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "localTargetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "localTargetW" ((PVar "prog") (PVar "env") (PVar "name")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "name")) (EVar "env")) (arm (PCon "LocalBinder" (PVar "ord")) () (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "rawSlotKeyW") (EVar "ord")) (EVar "name"))) (EFieldAccess (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "localSlots") "value")) (arm (PCon "Some" (PVar "slot")) () (EApp (EVar "intToString") (EApp (EVar "slotIndex") (EVar "slot")))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm: missing numeric local for binder ")) (EVar "ord")))))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm: missing scoped binder for local ")) (EVar "name"))))) (EMatch (EApp (EApp (EVar "envLookup") (EVar "name")) (EVar "env")) (arm (PCon "LocalSynthetic" (PVar "i")) () (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wParamId") (EApp (EVar "ParamPosition") (EVar "i"))))) (arm PWild () (EBinOp "++" (ELit (LString "$")) (EApp (EVar "gname") (EVar "name")))))))
(DTypeSig true "mintLocalW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "Unit")))))
(DFunDef false "mintLocalW" ((PVar "prog") (PVar "name") (PVar "bid")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "progFnCtx") (EVar "prog"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "rawSlotKeyW") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "name"))) (DoLet false false (PVar "index") (EFieldAccess (EFieldAccess (EVar "ctx") "nextLocal") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "nextLocal")) (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "localSlots")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EVar "LocalSlot") (EVar "index")) (EVar "WInt63"))) (EFieldAccess (EFieldAccess (EVar "ctx") "localSlots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "localTypes")) (EBinOp "::" (EVar "WInt63") (EFieldAccess (EFieldAccess (EVar "ctx") "localTypes") "value"))))) (ELit LUnit)))
(DTypeSig true "installRawParamsW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit")))))
(DFunDef false "installRawParamsW" ((PVar "prog") (PVar "index") (PList)) (EApp (EApp (EVar "$setRef") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "nextLocal")) (EVar "index")))
(DFunDef false "installRawParamsW" ((PVar "prog") (PVar "index") (PCons (PVar "pat") (PVar "rest"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "progFnCtx") (EVar "prog"))) (DoLet false false PWild (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") PWild (PVar "bid")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "localSlots")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "rawSlotKeyW") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "x"))) (EApp (EApp (EVar "LocalSlot") (EVar "index")) (EVar "WInt63"))) (EFieldAccess (EFieldAccess (EVar "ctx") "localSlots") "value")))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "installRawParamsW") (EVar "prog")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig true "numericDeclsW" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "numericDeclsW" ((PVar "prog")) (EApp (EApp (EVar "map") (ELam ((PVar "repr")) (EBinOp "++" (EBinOp "++" (ELit (LString "  (local ")) (EApp (EVar "physicalType") (EVar "repr"))) (ELit (LString ")"))))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "localTypes") "value"))))
(DTypeSig true "rawScratchW" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rawScratchW" ((PVar "prog")) (EIf (EBinOp "&&" (EApp (EVar "rawProgramW") (EVar "prog")) (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "useDivGuard") "value")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WScalarDivr")) (ELit (LInt 0))))) (ELit (LString " i64)")))) (EListLit)))
(DTypeSig true "clauseParamNames" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WParam")))))
(DFunDef false "clauseParamNames" ((PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "arity")) (EIf (EBinOp "&&" (EApp (EVar "allPlainParams") (EVar "pats")) (EApp (EVar "not") (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EApp (EApp (EApp (EVar "headParamNames") (EVar "pats")) (EApp (EVar "collectExprLocals") (EVar "body"))) (ELit (LInt 0))) (EApp (EVar "synthWParams") (EVar "arity"))))
(DFunDef false "clauseParamNames" (PWild (PVar "arity")) (EApp (EVar "synthWParams") (EVar "arity")))
(DTypeSig false "headParamNames" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WParam"))))))
(DFunDef false "headParamNames" ((PList) PWild PWild) (EListLit))
(DFunDef false "headParamNames" ((PCons (PVar "p") (PVar "ps")) (PVar "inner") (PVar "i")) (EBlock (DoLet false false (PVar "chosen") (EMatch (EVar "p") (arm (PCon "PVar" (PVar "x") PWild PWild) () (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "inner")) (EApp (EVar "ParamPosition") (EVar "i")) (EApp (EVar "WSource") (EVar "x")))) (arm PWild () (EApp (EVar "ParamPosition") (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "chosen") (EApp (EApp (EApp (EVar "headParamNames") (EVar "ps")) (EVar "inner")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig true "clauseLocals" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clauseLocals" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (EVar "oneClauseLocals")) (EVar "clauses")))
(DTypeSig false "oneClauseLocals" (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "oneClauseLocals" ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats")) (EApp (EVar "collectExprLocals") (EVar "body"))))
(DTypeSig true "localDeclRef" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "localDeclRef" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "gname") (EVar "l"))) (ELit (LString " (ref eq))"))))
(DTypeSig true "projLocalName" (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "projLocalName" ((PCon "RDict" (PVar "d")) (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "$p"))) (EApp (EVar "$core.display") (EApp (EVar "projPathWord") (EVar "path")))) (ELit (LString ""))))
(DFunDef false "projLocalName" ((PCon "RDictFwd" (PVar "d")) (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "$p"))) (EApp (EVar "$core.display") (EApp (EVar "projPathWord") (EVar "path")))) (ELit (LString ""))))
(DFunDef false "projLocalName" ((PCon "RProj" (PVar "r") (PVar "p")) (PVar "path")) (EApp (EApp (EVar "projLocalName") (EVar "r")) (EBinOp "++" (EVar "p") (EVar "path"))))
(DFunDef false "projLocalName" (PWild (PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "$proj$p")) (EApp (EVar "$core.display") (EApp (EVar "projPathWord") (EVar "path")))) (ELit (LString ""))))
(DTypeSig false "projPathWord" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "projPathWord" ((PVar "path")) (EApp (EApp (EVar "joinWith") (ELit (LString "_"))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "path"))))
(DTypeSig true "dictLocalName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "dictLocalName" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$ev$")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "dictLocalNames" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dictLocalNames" ((PVar "routes")) (EApp (EApp (EVar "map") (EVar "dictLocalName")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "routeCount") (EApp (EVar "sharedRoutes") (EVar "routes"))))))
(DTypeSig true "collectBindLocals" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectBindLocals" ((PCon "CBind" PWild (PList (PCon "CClause" PWild (PVar "body"))) PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "body")))
(DFunDef false "collectBindLocals" (PWild) (EListLit))
(DTypeSig true "collectExprLocals" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectExprLocals" ((PCon "CLet" PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EBinOp "::" (EVar "x") (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "e1")) (EApp (EVar "collectExprLocals") (EVar "e2")))))
(DFunDef false "collectExprLocals" ((PCon "CLet" PWild (PVar "pat") (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "e1")) (EApp (EVar "collectExprLocals") (EVar "e2")))))
(DFunDef false "collectExprLocals" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "l")) (EApp (EVar "collectExprLocals") (EVar "r"))))
(DFunDef false "collectExprLocals" ((PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "x")))
(DFunDef false "collectExprLocals" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "c")) (EApp (EVar "collectExprLocals") (EVar "t"))) (EApp (EVar "collectExprLocals") (EVar "f"))))
(DFunDef false "collectExprLocals" ((PAs "app" (PCon "CApp" (PVar "f") (PVar "args") PWild))) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") PWild)) () (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "g")) (EApp (EVar "collectExprLocals") (EVar "body")))) (arm (PCon "None") () (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "f")) (EApp (EApp (EVar "flatMap") (EVar "collectExprLocals")) (EVar "args"))))))
(DFunDef false "collectExprLocals" ((PCon "CTuple" (PVar "items"))) (EApp (EApp (EVar "flatMap") (EVar "collectExprLocals")) (EVar "items")))
(DFunDef false "collectExprLocals" ((PCon "CList" (PVar "items"))) (EApp (EApp (EVar "flatMap") (EVar "collectExprLocals")) (EVar "items")))
(DFunDef false "collectExprLocals" ((PCon "CArray" (PVar "items"))) (EApp (EApp (EVar "flatMap") (EVar "collectExprLocals")) (EVar "items")))
(DFunDef false "collectExprLocals" ((PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "flatMap") (EVar "collectFieldLocals")) (EVar "fields")))
(DFunDef false "collectExprLocals" ((PCon "CFieldAccess" (PVar "base") PWild PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "base")))
(DFunDef false "collectExprLocals" ((PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "base")) (EApp (EApp (EVar "flatMap") (EVar "collectFieldLocals")) (EVar "fields"))))
(DFunDef false "collectExprLocals" ((PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "base")) (EApp (EApp (EVar "flatMap") (EVar "collectFieldLocals")) (EVar "fields"))))
(DFunDef false "collectExprLocals" ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "lo")) (EApp (EVar "collectExprLocals") (EVar "hi"))))
(DFunDef false "collectExprLocals" ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "lo")) (EApp (EVar "collectExprLocals") (EVar "hi"))))
(DFunDef false "collectExprLocals" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "collectStmtLocals")) (EVar "stmts")))
(DFunDef false "collectExprLocals" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "scrut")) (EApp (EApp (EVar "flatMap") (EVar "collectArmLocals")) (EVar "arms"))))
(DFunDef false "collectExprLocals" ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "scrut")) (EApp (EApp (EVar "flatMap") (EVar "collectArmLocals")) (EVar "arms"))))
(DFunDef false "collectExprLocals" ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EVar "flatMap") (EVar "collectLgValLocals")) (EVar "binds"))) (EApp (EVar "collectExprLocals") (EVar "body"))))
(DFunDef false "collectExprLocals" ((PCon "CMethod" PWild (PAs "ev" (PCon "MethodEvidence" PWild PWild (PCon "RProj" (PVar "r") (PVar "path")) PWild PWild)))) (EBinOp "::" (EApp (EApp (EVar "projLocalName") (EVar "r")) (EVar "path")) (EApp (EVar "dictLocalNames") (EBinOp "::" (EApp (EVar "receiverEvidence") (EVar "ev")) (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "collectExprLocals" ((PCon "CMethod" PWild (PVar "ev"))) (EApp (EVar "dictLocalNames") (EBinOp "::" (EApp (EVar "receiverEvidence") (EVar "ev")) (EFieldAccess (EVar "ev") "meContext"))))
(DFunDef false "collectExprLocals" ((PCon "CDict" PWild (PVar "routes"))) (EApp (EVar "dictLocalNames") (EVar "routes")))
(DFunDef false "collectExprLocals" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "collectExprLocals") (EVar "e")))
(DFunDef false "collectExprLocals" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild))) (EListLit))
(DTypeSig false "collectFieldLocals" (TyFun (TyCon "CField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFieldLocals" ((PCon "CField" PWild PWild (PVar "value"))) (EApp (EVar "collectExprLocals") (EVar "value")))
(DTypeSig false "collectLgValLocals" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectLgValLocals" ((PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "rhs")))
(DFunDef false "collectLgValLocals" (PWild) (EListLit))
(DTypeSig false "collectStmtLocals" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectStmtLocals" ((PCon "CSExpr" (PVar "ex"))) (EApp (EVar "collectExprLocals") (EVar "ex")))
(DFunDef false "collectStmtLocals" ((PCon "CSLet" PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "ex"))) (EBinOp "::" (EVar "x") (EApp (EVar "collectExprLocals") (EVar "ex"))))
(DFunDef false "collectStmtLocals" ((PCon "CSLet" PWild (PVar "pat") (PVar "ex"))) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EVar "collectExprLocals") (EVar "ex"))))
(DFunDef false "collectStmtLocals" ((PCon "CSAssign" PWild (PVar "ex"))) (EApp (EVar "collectExprLocals") (EVar "ex")))
(DTypeSig true "scratchLocal" (TyFun (TyCon "Prog") (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "scratchLocal" ((PVar "prog") (PVar "family") (PVar "depth")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "family")) (EVar "depth")))) (DoLet false false (PVar "ctx") (EApp (EVar "progFnCtx") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scratchUsed")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "depth")) (EUnOp "!" (EFieldAccess (EVar "ctx") "scratchUsed"))))) (DoExpr (EBinOp "++" (ELit (LString "$")) (EVar "name")))))
(DTypeSig true "scratchLocalDecls" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "scratchLocalDecls" ((PVar "prog")) (EBlock (DoLet false false (PVar "used") (EFieldAccess (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "scratchUsed") "value")) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "used")) (ELit (LInt 0))) (EListLit) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "scratchLocalsAtDepth") (EVar "used")) (EVar "d")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "foldMaxI") (EApp (EVar "values") (EVar "used"))))))))))
(DTypeSig false "scratchLocalsAtDepth" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchLocalsAtDepth" ((PVar "used") (PVar "d")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "family") (PVar "ty"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "family")) (EVar "d")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "used")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ")")))) (EListLit)))))) (EVar "scratchLocalKinds")))
(DTypeSig true "divrLocal" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "divrLocal" ((PVar "prog") (PVar "d")) (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Divr")) (EVar "d")))
(DTypeSig false "scratchLocalKinds" (TyApp (TyCon "List") (TyTuple (TyCon "WN.WasmGeneratedFamily") (TyCon "String"))))
(DFunDef false "scratchLocalKinds" () (EListLit (ETuple (EVar "WN.WScratch") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.WGuard") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Rlacc") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Rli") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Rllo") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Raarr") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Rai") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Ralo") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Racnt") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Ixarr") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Ixi") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Slsrc") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Sldst") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Sllo") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Sllen") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Aexi") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Aexn") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Aexarr") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Aexlst") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Aexf") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Aexv") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Aexbits") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Rub") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Oargs") (ELit (LString "(ref null $argarr)"))) (ETuple (EVar "WN.W7Divr") (ELit (LString "i64"))) (ETuple (EVar "WN.WTrapOperand") (ELit (LString "(ref eq)")))))
(DTypeSig false "collectArmLocals" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectArmLocals" ((PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "collectGuardLocals")) (EVar "guards"))) (EApp (EVar "collectExprLocals") (EVar "body"))))
(DFunDef false "collectArmLocals" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "collectGuardLocals")) (EVar "guards"))))
(DTypeSig false "collectGuardLocals" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectGuardLocals" ((PCon "CGBool" (PVar "g"))) (EApp (EVar "collectExprLocals") (EVar "g")))
(DFunDef false "collectGuardLocals" ((PCon "CGBind" (PVar "p") (PVar "e"))) (EBinOp "++" (EApp (EVar "patBinders") (EVar "p")) (EApp (EVar "collectExprLocals") (EVar "e"))))
(DTypeSig true "maxIndexAt" (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAt" ((PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) (PVar "d")) (EBlock (DoLet false false (PVar "scrutI") (EApp (EApp (EVar "maxIndexAt") (EVar "scrut")) (EVar "d"))) (DoLet false false (PVar "treeI") (EApp (EApp (EVar "maxIndexTree") (EVar "tree")) (EBinOp "+" (EVar "d") (ELit (LInt 1))))) (DoLet false false (PVar "armDepth") (EBinOp "+" (EBinOp "+" (EVar "d") (ELit (LInt 1))) (EApp (EVar "treeSwitchNesting") (EVar "tree")))) (DoLet false false (PVar "armsI") (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "maxIndexAtArm") (EVar "a")) (EVar "armDepth")))) (EVar "arms")))) (DoExpr (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EVar "scrutI")) (EApp (EApp (EVar "maxI") (EVar "treeI")) (EVar "armsI")))))))
(DFunDef false "maxIndexAt" ((PCon "CMatch" (PVar "scrut") (PVar "arms")) (PVar "d")) (EBlock (DoLet false false (PVar "scrutI") (EApp (EApp (EVar "maxIndexAt") (EVar "scrut")) (EVar "d"))) (DoLet false false (PVar "armsI") (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "maxIndexAtArm") (EVar "a")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "arms")))) (DoExpr (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EVar "scrutI")) (EVar "armsI"))))))
(DFunDef false "maxIndexAt" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f")) (PVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "t")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "f")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CLet" PWild (PVar "pat") (PVar "a") (PVar "b")) (PVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EApp (EVar "letStashIndex") (EVar "pat")) (EVar "a")) (EVar "d"))) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CBinPrim" (PVar "op") (PVar "a") (PVar "b") PWild PWild) (PVar "d")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EApp (EApp (EVar "maxI") (EVar "d")) (EVar "sub")) (EVar "sub")))))
(DFunDef false "maxIndexAt" ((PCon "CUnOp" PWild (PVar "a") PWild PWild) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d")))
(DFunDef false "maxIndexAt" ((PAs "app" (PCon "CApp" (PVar "f") (PVar "args") PWild)) (PVar "d")) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") PWild)) () (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "g")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "body")) (EVar "d")))) (arm (PCon "None") () (EApp (EVar "foldMaxI") (EBinOp "::" (EApp (EApp (EVar "maxIndexAt") (EVar "f")) (EVar "d")) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d")))) (EVar "args")))))))
(DFunDef false "maxIndexAt" ((PCon "CBlock" (PVar "stmts")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "maxIndexAtStmt") (EVar "s")) (EVar "d")))) (EVar "stmts"))))
(DFunDef false "maxIndexAt" ((PCon "CLetGroup" (PVar "binds") (PVar "body")) (PVar "d")) (EApp (EVar "foldMaxI") (EBinOp "::" (EApp (EApp (EVar "maxIndexAt") (EVar "body")) (EVar "d")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "maxIndexAtLgVal") (EVar "b")) (EVar "d")))) (EVar "binds")))))
(DFunDef false "maxIndexAt" ((PCon "CTuple" (PVar "es")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EVar "x")) (EVar "d")))) (EVar "es"))))
(DFunDef false "maxIndexAt" ((PCon "CList" (PVar "es")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EVar "x")) (EVar "d")))) (EVar "es"))))
(DFunDef false "maxIndexAt" ((PCon "CArray" (PVar "es")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EVar "x")) (EVar "d")))) (EVar "es"))))
(DFunDef false "maxIndexAt" ((PCon "CRecord" PWild (PVar "fields")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EApp (EVar "cFieldExpr") (EVar "x"))) (EVar "d")))) (EVar "fields"))))
(DFunDef false "maxIndexAt" ((PCon "CRecordUpdate" PWild (PVar "b") (PVar "fields")) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d"))) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EApp (EVar "cFieldExpr") (EVar "x"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "fields"))))))
(DFunDef false "maxIndexAt" ((PCon "CVariantUpdate" PWild (PVar "b") (PVar "fields")) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d"))) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EApp (EVar "cFieldExpr") (EVar "x"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "fields"))))))
(DFunDef false "maxIndexAt" ((PCon "CFieldAccess" (PVar "e1") PWild PWild PWild) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e1")) (EVar "d")))
(DFunDef false "maxIndexAt" ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "lo")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "hi")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "lo")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "hi")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CStatic" (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))
(DFunDef false "maxIndexAt" (PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DTypeSig false "maxIndexAtArm" (TyFun (TyCon "CArm") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAtArm" ((PVar "arm") (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))) (EApp (EVar "armChildren") (EVar "arm")))))
(DTypeSig false "treeSwitchNesting" (TyFun (TyCon "CTree") (TyCon "Int")))
(DFunDef false "treeSwitchNesting" ((PCon "CTFail" PWild)) (ELit (LInt 0)))
(DFunDef false "treeSwitchNesting" ((PCon "CTLeaf" PWild)) (ELit (LInt 0)))
(DFunDef false "treeSwitchNesting" ((PCon "CTGuard" PWild (PVar "fail"))) (EApp (EVar "treeSwitchNesting") (EVar "fail")))
(DFunDef false "treeSwitchNesting" ((PCon "CTDrop" (PVar "sub"))) (EApp (EVar "treeSwitchNesting") (EVar "sub")))
(DFunDef false "treeSwitchNesting" ((PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EBlock (DoLet false false (PVar "bd") (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EVar "treeSwitchNesting") (EApp (EVar "branchSub") (EVar "b"))))) (EVar "branches")))) (DoExpr (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "maxI") (EVar "bd")) (EApp (EVar "treeSwitchNesting") (EVar "dft")))))))
(DTypeSig false "maxIndexAtLgVal" (TyFun (TyCon "CBind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAtLgVal" ((PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild PWild) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "rhs")) (EVar "d")))
(DFunDef false "maxIndexAtLgVal" (PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DTypeSig false "maxIndexAtStmt" (TyFun (TyCon "CStmt") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAtStmt" ((PCon "CSExpr" (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))
(DFunDef false "maxIndexAtStmt" ((PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EApp (EVar "letStashIndex") (EVar "pat")) (EVar "e")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d"))))
(DFunDef false "maxIndexAtStmt" ((PCon "CSAssign" PWild (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))
(DTypeSig false "letStashIndex" (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "letStashIndex" ((PCon "PVar" PWild PWild PWild) PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "letStashIndex" ((PCon "PWild") PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "letStashIndex" (PWild (PVar "e") (PVar "d")) (EBinOp "+" (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")) (ELit (LInt 1))))
(DTypeSig false "maxIndexTree" (TyFun (TyCon "CTree") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexTree" ((PCon "CTFail" PWild) (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "maxIndexTree" ((PCon "CTLeaf" PWild) (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "maxIndexTree" ((PCon "CTGuard" PWild (PVar "fail")) (PVar "d")) (EApp (EApp (EVar "maxIndexTree") (EVar "fail")) (EVar "d")))
(DFunDef false "maxIndexTree" ((PCon "CTDrop" (PVar "sub")) (PVar "d")) (EApp (EApp (EVar "maxIndexTree") (EVar "sub")) (EVar "d")))
(DFunDef false "maxIndexTree" ((PCon "CTSwitch" (PVar "branches") (PVar "dft")) (PVar "d")) (EBlock (DoLet false false (PVar "bd") (EApp (EVar "foldMaxI") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "maxIndexTree") (EApp (EVar "branchSub") (EVar "b"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "branches")))) (DoExpr (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EVar "bd")) (EApp (EApp (EVar "maxIndexTree") (EVar "dft")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))))))
(DTypeSig false "branchSub" (TyFun (TyCon "CTBranch") (TyCon "CTree")))
(DFunDef false "branchSub" ((PCon "CTBranch" PWild (PVar "sub"))) (EVar "sub"))
(DTypeSig false "foldMaxI" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "foldMaxI" ((PList)) (ELit (LInt 0)))
(DFunDef false "foldMaxI" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "maxI") (EVar "x")) (EApp (EVar "foldMaxI") (EVar "xs"))))
(DTypeSig true "notIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "notIn" ((PVar "xs")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EVar "xs")) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "names")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "routeCount" false) (mem "sharedRoutes" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "LocalSlot" true) (mem "WasmRepr" true) (mem "physicalType" false) (mem "slotIndex" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "exprHasFallthrough" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "EnvRef" true) (mem "envLookup" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "armChildren" false) (mem "bindName" false) (mem "patBinders" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "MethodEvidence" true) (mem "receiverEvidence" false) (mem "runtimeBoundKind" false))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("map") ((mem "values" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "binderOrdinal" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinWith" false) (mem "maxI" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "syntheticLocalName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "allPlainParams" false) (mem "synthWParams" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false) (mem "rawProgramW" false))))
(DTypeSig true "fileBoundW" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "fileBoundW" ((PVar "app")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "name") PWild) (PList (PVar "g") (PCon "CLam" (PList (PCon "PWild")) (PVar "b")))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EVar "g") (EVar "b") (EVar "kind")))) (EApp (EVar "runtimeBoundKind") (EVar "name")))) (arm PWild () (EVar "None"))))
(DTypeSig true "cFieldExpr" (TyFun (TyCon "CField") (TyCon "CExpr")))
(DFunDef false "cFieldExpr" ((PCon "CField" PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "rawSlotKeyW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rawSlotKeyW" ((PVar "ord") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ord"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "localTargetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "localTargetW" ((PVar "prog") (PVar "env") (PVar "name")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "name")) (EVar "env")) (arm (PCon "LocalBinder" (PVar "ord")) () (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "rawSlotKeyW") (EVar "ord")) (EVar "name"))) (EFieldAccess (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "localSlots") "value")) (arm (PCon "Some" (PVar "slot")) () (EApp (EVar "intToString") (EApp (EVar "slotIndex") (EVar "slot")))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm: missing numeric local for binder ")) (EVar "ord")))))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm: missing scoped binder for local ")) (EVar "name"))))) (EMatch (EApp (EApp (EVar "envLookup") (EVar "name")) (EVar "env")) (arm (PCon "LocalSynthetic" (PVar "i")) () (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wParamId") (EApp (EVar "ParamPosition") (EVar "i"))))) (arm PWild () (EBinOp "++" (ELit (LString "$")) (EApp (EVar "gname") (EVar "name")))))))
(DTypeSig true "mintLocalW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "Unit")))))
(DFunDef false "mintLocalW" ((PVar "prog") (PVar "name") (PVar "bid")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "progFnCtx") (EVar "prog"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "rawSlotKeyW") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "name"))) (DoLet false false (PVar "index") (EFieldAccess (EFieldAccess (EVar "ctx") "nextLocal") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "nextLocal")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "localSlots")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EVar "LocalSlot") (EMethodRef "index")) (EVar "WInt63"))) (EFieldAccess (EFieldAccess (EVar "ctx") "localSlots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "localTypes")) (EBinOp "::" (EVar "WInt63") (EFieldAccess (EFieldAccess (EVar "ctx") "localTypes") "value"))))) (ELit LUnit)))
(DTypeSig true "installRawParamsW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit")))))
(DFunDef false "installRawParamsW" ((PVar "prog") (PVar "index") (PList)) (EApp (EApp (EVar "$setRef") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "nextLocal")) (EMethodRef "index")))
(DFunDef false "installRawParamsW" ((PVar "prog") (PVar "index") (PCons (PVar "pat") (PVar "rest"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "progFnCtx") (EVar "prog"))) (DoLet false false PWild (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") PWild (PVar "bid")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "localSlots")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "rawSlotKeyW") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "x"))) (EApp (EApp (EVar "LocalSlot") (EMethodRef "index")) (EVar "WInt63"))) (EFieldAccess (EFieldAccess (EVar "ctx") "localSlots") "value")))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "installRawParamsW") (EVar "prog")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig true "numericDeclsW" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "numericDeclsW" ((PVar "prog")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "repr")) (EBinOp "++" (EBinOp "++" (ELit (LString "  (local ")) (EApp (EVar "physicalType") (EVar "repr"))) (ELit (LString ")"))))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "localTypes") "value"))))
(DTypeSig true "rawScratchW" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rawScratchW" ((PVar "prog")) (EIf (EBinOp "&&" (EApp (EVar "rawProgramW") (EVar "prog")) (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "useDivGuard") "value")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WScalarDivr")) (ELit (LInt 0))))) (ELit (LString " i64)")))) (EListLit)))
(DTypeSig true "clauseParamNames" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WParam")))))
(DFunDef false "clauseParamNames" ((PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "arity")) (EIf (EBinOp "&&" (EApp (EVar "allPlainParams") (EVar "pats")) (EApp (EVar "not") (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EApp (EApp (EApp (EVar "headParamNames") (EVar "pats")) (EApp (EVar "collectExprLocals") (EVar "body"))) (ELit (LInt 0))) (EApp (EVar "synthWParams") (EVar "arity"))))
(DFunDef false "clauseParamNames" (PWild (PVar "arity")) (EApp (EVar "synthWParams") (EVar "arity")))
(DTypeSig false "headParamNames" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WParam"))))))
(DFunDef false "headParamNames" ((PList) PWild PWild) (EListLit))
(DFunDef false "headParamNames" ((PCons (PVar "p") (PVar "ps")) (PVar "inner") (PVar "i")) (EBlock (DoLet false false (PVar "chosen") (EMatch (EVar "p") (arm (PCon "PVar" (PVar "x") PWild PWild) () (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "inner")) (EApp (EVar "ParamPosition") (EVar "i")) (EApp (EVar "WSource") (EVar "x")))) (arm PWild () (EApp (EVar "ParamPosition") (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "chosen") (EApp (EApp (EApp (EVar "headParamNames") (EVar "ps")) (EVar "inner")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig true "clauseLocals" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clauseLocals" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (EVar "oneClauseLocals")) (EVar "clauses")))
(DTypeSig false "oneClauseLocals" (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "oneClauseLocals" ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats")) (EApp (EVar "collectExprLocals") (EVar "body"))))
(DTypeSig true "localDeclRef" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "localDeclRef" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "gname") (EVar "l"))) (ELit (LString " (ref eq))"))))
(DTypeSig true "projLocalName" (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "projLocalName" ((PCon "RDict" (PVar "d")) (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "$p"))) (EApp (EVar "$core.display") (EApp (EVar "projPathWord") (EVar "path")))) (ELit (LString ""))))
(DFunDef false "projLocalName" ((PCon "RDictFwd" (PVar "d")) (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "$p"))) (EApp (EVar "$core.display") (EApp (EVar "projPathWord") (EVar "path")))) (ELit (LString ""))))
(DFunDef false "projLocalName" ((PCon "RProj" (PVar "r") (PVar "p")) (PVar "path")) (EApp (EApp (EVar "projLocalName") (EVar "r")) (EBinOp "++" (EVar "p") (EVar "path"))))
(DFunDef false "projLocalName" (PWild (PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "$proj$p")) (EApp (EVar "$core.display") (EApp (EVar "projPathWord") (EVar "path")))) (ELit (LString ""))))
(DTypeSig false "projPathWord" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "projPathWord" ((PVar "path")) (EApp (EApp (EVar "joinWith") (ELit (LString "_"))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "path"))))
(DTypeSig true "dictLocalName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "dictLocalName" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$ev$")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "dictLocalNames" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dictLocalNames" ((PVar "routes")) (EApp (EApp (EMethodRef "map") (EVar "dictLocalName")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "routeCount") (EApp (EVar "sharedRoutes") (EVar "routes"))))))
(DTypeSig true "collectBindLocals" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectBindLocals" ((PCon "CBind" PWild (PList (PCon "CClause" PWild (PVar "body"))) PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "body")))
(DFunDef false "collectBindLocals" (PWild) (EListLit))
(DTypeSig true "collectExprLocals" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectExprLocals" ((PCon "CLet" PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EBinOp "::" (EVar "x") (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "e1")) (EApp (EVar "collectExprLocals") (EVar "e2")))))
(DFunDef false "collectExprLocals" ((PCon "CLet" PWild (PVar "pat") (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "e1")) (EApp (EVar "collectExprLocals") (EVar "e2")))))
(DFunDef false "collectExprLocals" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "l")) (EApp (EVar "collectExprLocals") (EVar "r"))))
(DFunDef false "collectExprLocals" ((PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "x")))
(DFunDef false "collectExprLocals" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "c")) (EApp (EVar "collectExprLocals") (EVar "t"))) (EApp (EVar "collectExprLocals") (EVar "f"))))
(DFunDef false "collectExprLocals" ((PAs "app" (PCon "CApp" (PVar "f") (PVar "args") PWild))) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") PWild)) () (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "g")) (EApp (EVar "collectExprLocals") (EVar "body")))) (arm (PCon "None") () (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "f")) (EApp (EApp (EDictApp "flatMap") (EVar "collectExprLocals")) (EVar "args"))))))
(DFunDef false "collectExprLocals" ((PCon "CTuple" (PVar "items"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectExprLocals")) (EVar "items")))
(DFunDef false "collectExprLocals" ((PCon "CList" (PVar "items"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectExprLocals")) (EVar "items")))
(DFunDef false "collectExprLocals" ((PCon "CArray" (PVar "items"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectExprLocals")) (EVar "items")))
(DFunDef false "collectExprLocals" ((PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectFieldLocals")) (EVar "fields")))
(DFunDef false "collectExprLocals" ((PCon "CFieldAccess" (PVar "base") PWild PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "base")))
(DFunDef false "collectExprLocals" ((PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "base")) (EApp (EApp (EDictApp "flatMap") (EVar "collectFieldLocals")) (EVar "fields"))))
(DFunDef false "collectExprLocals" ((PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "base")) (EApp (EApp (EDictApp "flatMap") (EVar "collectFieldLocals")) (EVar "fields"))))
(DFunDef false "collectExprLocals" ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "lo")) (EApp (EVar "collectExprLocals") (EVar "hi"))))
(DFunDef false "collectExprLocals" ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "lo")) (EApp (EVar "collectExprLocals") (EVar "hi"))))
(DFunDef false "collectExprLocals" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "collectStmtLocals")) (EVar "stmts")))
(DFunDef false "collectExprLocals" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "scrut")) (EApp (EApp (EDictApp "flatMap") (EVar "collectArmLocals")) (EVar "arms"))))
(DFunDef false "collectExprLocals" ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "++" (EApp (EVar "collectExprLocals") (EVar "scrut")) (EApp (EApp (EDictApp "flatMap") (EVar "collectArmLocals")) (EVar "arms"))))
(DFunDef false "collectExprLocals" ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (EVar "collectLgValLocals")) (EVar "binds"))) (EApp (EVar "collectExprLocals") (EVar "body"))))
(DFunDef false "collectExprLocals" ((PCon "CMethod" PWild (PAs "ev" (PCon "MethodEvidence" PWild PWild (PCon "RProj" (PVar "r") (PVar "path")) PWild PWild)))) (EBinOp "::" (EApp (EApp (EVar "projLocalName") (EVar "r")) (EVar "path")) (EApp (EVar "dictLocalNames") (EBinOp "::" (EApp (EVar "receiverEvidence") (EVar "ev")) (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "collectExprLocals" ((PCon "CMethod" PWild (PVar "ev"))) (EApp (EVar "dictLocalNames") (EBinOp "::" (EApp (EVar "receiverEvidence") (EVar "ev")) (EFieldAccess (EVar "ev") "meContext"))))
(DFunDef false "collectExprLocals" ((PCon "CDict" PWild (PVar "routes"))) (EApp (EVar "dictLocalNames") (EVar "routes")))
(DFunDef false "collectExprLocals" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "collectExprLocals") (EVar "e")))
(DFunDef false "collectExprLocals" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild))) (EListLit))
(DTypeSig false "collectFieldLocals" (TyFun (TyCon "CField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFieldLocals" ((PCon "CField" PWild PWild (PVar "value"))) (EApp (EVar "collectExprLocals") (EVar "value")))
(DTypeSig false "collectLgValLocals" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectLgValLocals" ((PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild PWild)) (EApp (EVar "collectExprLocals") (EVar "rhs")))
(DFunDef false "collectLgValLocals" (PWild) (EListLit))
(DTypeSig false "collectStmtLocals" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectStmtLocals" ((PCon "CSExpr" (PVar "ex"))) (EApp (EVar "collectExprLocals") (EVar "ex")))
(DFunDef false "collectStmtLocals" ((PCon "CSLet" PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "ex"))) (EBinOp "::" (EVar "x") (EApp (EVar "collectExprLocals") (EVar "ex"))))
(DFunDef false "collectStmtLocals" ((PCon "CSLet" PWild (PVar "pat") (PVar "ex"))) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EVar "collectExprLocals") (EVar "ex"))))
(DFunDef false "collectStmtLocals" ((PCon "CSAssign" PWild (PVar "ex"))) (EApp (EVar "collectExprLocals") (EVar "ex")))
(DTypeSig true "scratchLocal" (TyFun (TyCon "Prog") (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "scratchLocal" ((PVar "prog") (PVar "family") (PVar "depth")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "family")) (EVar "depth")))) (DoLet false false (PVar "ctx") (EApp (EVar "progFnCtx") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scratchUsed")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "depth")) (EUnOp "!" (EFieldAccess (EVar "ctx") "scratchUsed"))))) (DoExpr (EBinOp "++" (ELit (LString "$")) (EVar "name")))))
(DTypeSig true "scratchLocalDecls" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "scratchLocalDecls" ((PVar "prog")) (EBlock (DoLet false false (PVar "used") (EFieldAccess (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "scratchUsed") "value")) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "used")) (ELit (LInt 0))) (EListLit) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "scratchLocalsAtDepth") (EVar "used")) (EVar "d")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "foldMaxI") (EApp (EVar "values") (EVar "used"))))))))))
(DTypeSig false "scratchLocalsAtDepth" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchLocalsAtDepth" ((PVar "used") (PVar "d")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "family") (PVar "ty"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "family")) (EVar "d")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "used")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ")")))) (EListLit)))))) (EVar "scratchLocalKinds")))
(DTypeSig true "divrLocal" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "divrLocal" ((PVar "prog") (PVar "d")) (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Divr")) (EVar "d")))
(DTypeSig false "scratchLocalKinds" (TyApp (TyCon "List") (TyTuple (TyCon "WN.WasmGeneratedFamily") (TyCon "String"))))
(DFunDef false "scratchLocalKinds" () (EListLit (ETuple (EVar "WN.WScratch") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.WGuard") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Rlacc") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Rli") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Rllo") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Raarr") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Rai") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Ralo") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Racnt") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Ixarr") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Ixi") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Slsrc") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Sldst") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Sllo") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Sllen") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Aexi") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Aexn") (ELit (LString "i32"))) (ETuple (EVar "WN.W7Aexarr") (ELit (LString "(ref null $arr)"))) (ETuple (EVar "WN.W7Aexlst") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Aexf") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Aexv") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Aexbits") (ELit (LString "i64"))) (ETuple (EVar "WN.W7Rub") (ELit (LString "(ref eq)"))) (ETuple (EVar "WN.W7Oargs") (ELit (LString "(ref null $argarr)"))) (ETuple (EVar "WN.W7Divr") (ELit (LString "i64"))) (ETuple (EVar "WN.WTrapOperand") (ELit (LString "(ref eq)")))))
(DTypeSig false "collectArmLocals" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectArmLocals" ((PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "collectGuardLocals")) (EVar "guards"))) (EApp (EVar "collectExprLocals") (EVar "body"))))
(DFunDef false "collectArmLocals" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "collectGuardLocals")) (EVar "guards"))))
(DTypeSig false "collectGuardLocals" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectGuardLocals" ((PCon "CGBool" (PVar "g"))) (EApp (EVar "collectExprLocals") (EVar "g")))
(DFunDef false "collectGuardLocals" ((PCon "CGBind" (PVar "p") (PVar "e"))) (EBinOp "++" (EApp (EVar "patBinders") (EVar "p")) (EApp (EVar "collectExprLocals") (EVar "e"))))
(DTypeSig true "maxIndexAt" (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAt" ((PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) (PVar "d")) (EBlock (DoLet false false (PVar "scrutI") (EApp (EApp (EVar "maxIndexAt") (EVar "scrut")) (EVar "d"))) (DoLet false false (PVar "treeI") (EApp (EApp (EVar "maxIndexTree") (EVar "tree")) (EBinOp "+" (EVar "d") (ELit (LInt 1))))) (DoLet false false (PVar "armDepth") (EBinOp "+" (EBinOp "+" (EVar "d") (ELit (LInt 1))) (EApp (EVar "treeSwitchNesting") (EVar "tree")))) (DoLet false false (PVar "armsI") (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "maxIndexAtArm") (EVar "a")) (EVar "armDepth")))) (EVar "arms")))) (DoExpr (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EVar "scrutI")) (EApp (EApp (EVar "maxI") (EVar "treeI")) (EVar "armsI")))))))
(DFunDef false "maxIndexAt" ((PCon "CMatch" (PVar "scrut") (PVar "arms")) (PVar "d")) (EBlock (DoLet false false (PVar "scrutI") (EApp (EApp (EVar "maxIndexAt") (EVar "scrut")) (EVar "d"))) (DoLet false false (PVar "armsI") (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "maxIndexAtArm") (EVar "a")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "arms")))) (DoExpr (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EVar "scrutI")) (EVar "armsI"))))))
(DFunDef false "maxIndexAt" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f")) (PVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "t")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "f")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CLet" PWild (PVar "pat") (PVar "a") (PVar "b")) (PVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EApp (EVar "letStashIndex") (EVar "pat")) (EVar "a")) (EVar "d"))) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CBinPrim" (PVar "op") (PVar "a") (PVar "b") PWild PWild) (PVar "d")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EApp (EApp (EVar "maxI") (EVar "d")) (EMethodRef "sub")) (EMethodRef "sub")))))
(DFunDef false "maxIndexAt" ((PCon "CUnOp" PWild (PVar "a") PWild PWild) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d")))
(DFunDef false "maxIndexAt" ((PAs "app" (PCon "CApp" (PVar "f") (PVar "args") PWild)) (PVar "d")) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") PWild)) () (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "g")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "body")) (EVar "d")))) (arm (PCon "None") () (EApp (EVar "foldMaxI") (EBinOp "::" (EApp (EApp (EVar "maxIndexAt") (EVar "f")) (EVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "maxIndexAt") (EVar "a")) (EVar "d")))) (EVar "args")))))))
(DFunDef false "maxIndexAt" ((PCon "CBlock" (PVar "stmts")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "maxIndexAtStmt") (EVar "s")) (EVar "d")))) (EVar "stmts"))))
(DFunDef false "maxIndexAt" ((PCon "CLetGroup" (PVar "binds") (PVar "body")) (PVar "d")) (EApp (EVar "foldMaxI") (EBinOp "::" (EApp (EApp (EVar "maxIndexAt") (EVar "body")) (EVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "maxIndexAtLgVal") (EVar "b")) (EVar "d")))) (EVar "binds")))))
(DFunDef false "maxIndexAt" ((PCon "CTuple" (PVar "es")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EVar "x")) (EVar "d")))) (EVar "es"))))
(DFunDef false "maxIndexAt" ((PCon "CList" (PVar "es")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EVar "x")) (EVar "d")))) (EVar "es"))))
(DFunDef false "maxIndexAt" ((PCon "CArray" (PVar "es")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EVar "x")) (EVar "d")))) (EVar "es"))))
(DFunDef false "maxIndexAt" ((PCon "CRecord" PWild (PVar "fields")) (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EApp (EVar "cFieldExpr") (EVar "x"))) (EVar "d")))) (EVar "fields"))))
(DFunDef false "maxIndexAt" ((PCon "CRecordUpdate" PWild (PVar "b") (PVar "fields")) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d"))) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EApp (EVar "cFieldExpr") (EVar "x"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "fields"))))))
(DFunDef false "maxIndexAt" ((PCon "CVariantUpdate" PWild (PVar "b") (PVar "fields")) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "b")) (EVar "d"))) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "maxIndexAt") (EApp (EVar "cFieldExpr") (EVar "x"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "fields"))))))
(DFunDef false "maxIndexAt" ((PCon "CFieldAccess" (PVar "e1") PWild PWild PWild) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e1")) (EVar "d")))
(DFunDef false "maxIndexAt" ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "lo")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "hi")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "d")) (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "maxIndexAt") (EVar "lo")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "hi")) (EVar "d")))))
(DFunDef false "maxIndexAt" ((PCon "CStatic" (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))
(DFunDef false "maxIndexAt" (PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DTypeSig false "maxIndexAtArm" (TyFun (TyCon "CArm") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAtArm" ((PVar "arm") (PVar "d")) (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))) (EApp (EVar "armChildren") (EVar "arm")))))
(DTypeSig false "treeSwitchNesting" (TyFun (TyCon "CTree") (TyCon "Int")))
(DFunDef false "treeSwitchNesting" ((PCon "CTFail" PWild)) (ELit (LInt 0)))
(DFunDef false "treeSwitchNesting" ((PCon "CTLeaf" PWild)) (ELit (LInt 0)))
(DFunDef false "treeSwitchNesting" ((PCon "CTGuard" PWild (PVar "fail"))) (EApp (EVar "treeSwitchNesting") (EVar "fail")))
(DFunDef false "treeSwitchNesting" ((PCon "CTDrop" (PVar "sub"))) (EApp (EVar "treeSwitchNesting") (EMethodRef "sub")))
(DFunDef false "treeSwitchNesting" ((PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EBlock (DoLet false false (PVar "bd") (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EVar "treeSwitchNesting") (EApp (EVar "branchSub") (EVar "b"))))) (EVar "branches")))) (DoExpr (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "maxI") (EVar "bd")) (EApp (EVar "treeSwitchNesting") (EVar "dft")))))))
(DTypeSig false "maxIndexAtLgVal" (TyFun (TyCon "CBind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAtLgVal" ((PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild PWild) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "rhs")) (EVar "d")))
(DFunDef false "maxIndexAtLgVal" (PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DTypeSig false "maxIndexAtStmt" (TyFun (TyCon "CStmt") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexAtStmt" ((PCon "CSExpr" (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))
(DFunDef false "maxIndexAtStmt" ((PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxI") (EApp (EApp (EApp (EVar "letStashIndex") (EVar "pat")) (EVar "e")) (EVar "d"))) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d"))))
(DFunDef false "maxIndexAtStmt" ((PCon "CSAssign" PWild (PVar "e")) (PVar "d")) (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")))
(DTypeSig false "letStashIndex" (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "letStashIndex" ((PCon "PVar" PWild PWild PWild) PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "letStashIndex" ((PCon "PWild") PWild (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "letStashIndex" (PWild (PVar "e") (PVar "d")) (EBinOp "+" (EApp (EApp (EVar "maxIndexAt") (EVar "e")) (EVar "d")) (ELit (LInt 1))))
(DTypeSig false "maxIndexTree" (TyFun (TyCon "CTree") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxIndexTree" ((PCon "CTFail" PWild) (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "maxIndexTree" ((PCon "CTLeaf" PWild) (PVar "d")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))
(DFunDef false "maxIndexTree" ((PCon "CTGuard" PWild (PVar "fail")) (PVar "d")) (EApp (EApp (EVar "maxIndexTree") (EVar "fail")) (EVar "d")))
(DFunDef false "maxIndexTree" ((PCon "CTDrop" (PVar "sub")) (PVar "d")) (EApp (EApp (EVar "maxIndexTree") (EMethodRef "sub")) (EVar "d")))
(DFunDef false "maxIndexTree" ((PCon "CTSwitch" (PVar "branches") (PVar "dft")) (PVar "d")) (EBlock (DoLet false false (PVar "bd") (EApp (EVar "foldMaxI") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "maxIndexTree") (EApp (EVar "branchSub") (EVar "b"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "branches")))) (DoExpr (EApp (EApp (EVar "maxI") (EVar "d")) (EApp (EApp (EVar "maxI") (EVar "bd")) (EApp (EApp (EVar "maxIndexTree") (EVar "dft")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))))))))
(DTypeSig false "branchSub" (TyFun (TyCon "CTBranch") (TyCon "CTree")))
(DFunDef false "branchSub" ((PCon "CTBranch" PWild (PVar "sub"))) (EMethodRef "sub"))
(DTypeSig false "foldMaxI" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "foldMaxI" ((PList)) (ELit (LInt 0)))
(DFunDef false "foldMaxI" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "maxI") (EVar "x")) (EApp (EVar "foldMaxI") (EVar "xs"))))
(DTypeSig true "notIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "notIn" ((PVar "xs")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EVar "xs")) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "names")))))))
