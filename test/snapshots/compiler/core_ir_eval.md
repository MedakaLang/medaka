# META
source_lines=921
stages=DESUGAR,MARK
# SOURCE
-- Core IR evaluator — STAGE2-DESIGN §2.1's "trivial Core-IR tree-walker" that
-- closes the net-new-IR oracle gap by EQUIVALENCE: it evaluates the lowered Core
-- IR and its stdout/pp_value is diffed against the AST tree-walker (eval.mdk /
-- dev/eval_probe) over the whole fixture corpus.  Core IR is correct iff
-- evaluating it matches evaluating the AST.
--
-- It deliberately REUSES eval.mdk's runtime — the host `Value`, environment,
-- `apply`/dispatch/fall-through machinery, pattern matcher, arithmetic, externs
-- and pp_value — exactly the "reuse the host Value/GC/externs" the design
-- prescribes (Axis 2/§2.2).  A Core IR closure is a `VClosureF` (the host-fn
-- closure added to eval.mdk), so multi-clause functions and guard fall-through
-- run through the SAME `VMulti` + `VFallthrough` path the AST interpreter uses.
--
-- SLICE 1: the engine core — literals, lexically-addressed variables (resolved
-- by name for now; the slot-indexing consume-half is 2.0's parked rework),
-- application, lambdas, let / letrec / let-groups, match (with guards), if,
-- primitive binops (arith / compare / `::` / `++`), unary ops, tuples, lists,
-- ADT constructors + pattern matching, single- and multi-clause recursion.
-- SLICE 3: records (create / field access / update), refs (`Ref`/`setRef`/
-- `.value` externs + deref), arrays, ranges (list + array), index, slice, and
-- bare sequential blocks (`let mut` / `<-` rebinding) — the value-level helpers
-- are reused verbatim from eval.mdk, these arms only thread `ceval`.
-- SLICE 5: typeclass dispatch — impls/interface-defaults are lowered (Ty-free)
-- and installed into the driver's env as arg-tag-dispatched `VMulti`s (the same
-- values eval.mdk installs); `CMethod`/`CDict` arms consume the elaborated routes
-- on the typed lowering path.

import frontend.visibility.{ExportView(..)}
import frontend.ast.{
  unplaced, TyConOrigin(..), Lit(..), Pat(..), Addr(..), Decl, Expr(..),
  NameRef(..), Ident(..), Ns(..), Loc(..), noBinderId, identModule
}
import frontend.desugar.{mapDecl}
import types.extern_source.{runtimeExternSymbol}
import ir.core_ir.{
  CExpr(..),
  MethodEvidence(..),
  CArm(..),
  CGuard(..),
  CStmt(..),
  CField(..),
  CBind(..),
  CClause(..),
  CImplEntry(..),
  CImplBody(..),
  CProgram(..),
  CTree(..),
  CTBranch(..),
  CHead(..),
  FailSite(..),
}
import ir.core_ir_lower.{lowerGroupsWith, lowerImplsWithFacts}
import ir.method_facts.{instanceReqCounts, declaredMethodArities}
import ir.let_group.{cellExterns}
import types.program_facts.{ProgramFacts(..), emptyFacts}
import support.util.{dedup, contains, filterList, preludeModuleId}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}
import types.private_mangle.{mangleCtorCollisions}
import types.dispatch_keys.{MethodPositions, buildCtorToType}
import eval.value.{Value(..), EvalEnv(..), EnvFrame, force}
import eval.constructors.{
  makeCtor, boolSeeds, ctorToTypeRef, collectCtors, installCtorFieldOrders
}
import eval.render.{ppValue}
import eval.env.{
  indexedFrame, lookupEnv, extendEnv, pushFrame, findCell, startsWithAt,
  installFrameConsts, cellResult, lookupBinding, runtimeCellsOf,
  ffiExternNamesRef, externDeclNamesOfDecls
}
import eval.patterns.{matchPat}
import eval.records.{
  evalRecordUpdate, recordCreateValue, evalValueField, evalField,
  evalVariantUpdate, variantUpdateMiss
}
import eval.operators.{
  evalArithAt, evalUnopAt, consVal, appendVal, evalRange, rangeListMk,
  rangeArrayMk
}
import eval.clauses.{isNullary}
import eval.dispatch.{narrowToIface}
import eval.dict_params.{installDispatchTables}
import eval.dicts.{methodAtNarrow, requireMethodRoute}
import eval.expr.{applyDicts, applyMethodDicts, applyValues}
import eval.impls.{coalesceImpls, implMethodNames}
import eval.top_groups.{oneModuleFacts, initScope}
import eval.module_frames.{
  moduleExports, importsMapFor, withSubjectFull, importFrameOf, ModExports(..),
  preludeShadowNames, globalFramesWith, moduleGlobalFrames, coreImportExports,
  moduleCoreExports, CoreSurface(..), foreignCells
}
import eval.output.{readOutput, resetOutput}
import eval.externs.{externBindings}

-- ── the evaluator ─────────────────────────────────────────────────────────
export
ceval : EvalEnv (Value e) -> CExpr -> <e> Value e
ceval _ (CLit l) = litValue l
ceval env (CVar x _) = if startsWithAt x then VUnit else lookupEnv env x
-- The head and every argument are evaluated, left to right, before the head is
-- applied to any of them, whatever the call's mode: an over-applied function's
-- body runs after all its arguments.  A method or constrained function named by
-- the head is a function of its dictionaries, so its body runs after them too.
ceval env (CApp (f@(CMethod _ _ | CDict _ _)) args _) =
  let vs = cevalArgs env args
  applyValues (ceval env f) vs
ceval env (CApp f args _) =
  let fv = ceval env f
  applyValues fv (cevalArgs env args)
ceval env (CLam pats body) = VClosureF env pats (e => ceval e body)
ceval env (CLet True (PVar f _ _) e1 e2) = cevalRecLet env f e1 e2
ceval env (CLet _ pat e1 e2) = cevalLet env pat e1 e2
ceval env (CLetGroup binds body) = cevalLetGroup env binds body
ceval env (CMatch scrut arms) = cevalMatch env (ceval env scrut) arms
ceval env (CDecision scrut arms tree) =
  cevalDecision env (ceval env scrut) arms tree
ceval env (CIf c t e) = cevalIf env (ceval env c) t e
ceval env (CBinPrim op l r tag _) =
  cevalBinPrim op tag (ceval env l) (ceval env r)
ceval env (CUnOp op e _ loc) = evalUnopAt loc op (ceval env e)
ceval env (CTuple es) = VTuple (map (ceval env) es)
ceval env (CList es) = VList (map (ceval env) es)
ceval env (CBlock stmts) = cevalBlock env stmts
-- ── slice 3: records / refs / arrays / ranges / index / slice ──────────────
-- The value-level work (build / deref / index / range) is REUSED verbatim from
-- eval.mdk — these arms only thread `ceval` over the sub-expressions and hand the
-- resulting Values to eval.mdk's helpers, so the IR path and the AST path share
-- one runtime (the Axis-2 discipline).  Refs are plain externs (`Ref`/`setRef`)
-- reached through `CApp`/`CVar`; `.value` deref is `CFieldAccess _ "value"`.
ceval env (CArray es) = VArray (arrayFromList (map (ceval env) es))
ceval env (CRecord name fields) =
  recordCreateValue name (map (cevalField env) fields)
ceval env (CRecordUpdate _ base fields) =
  evalRecordUpdate (ceval env base) (map (cevalField env) fields)
ceval env (CVariantUpdate con base fields) =
  evalVariantUpdate con (ceval env base) (map (cevalField env) fields)
ceval env (CFieldAccess e "value" _ _) = evalValueField (ceval env e)
ceval env (CFieldAccess e field _ _) = evalField (ceval env e) field
ceval env (CRangeList lo hi incl) =
  evalRange (ceval env lo) (ceval env hi) incl rangeListMk
ceval env (CRangeArray lo hi incl) =
  evalRange (ceval env lo) (ceval env hi) incl rangeArrayMk
-- typeclass dispatch read out of the elaborated routes (TYPED path only).
-- Mirrors eval.mdk's EMethodAt/EDictAt arms exactly; both paths share
-- methodReqCountRef state initialized by installDispatchTables (derives both
-- tables from one decl list). See .claude/dossier/traps.md § "[T-EVAL-LOCKSTEP]
-- evalModulesWith / cevalModules lockstep".
ceval env (CMethod name (MethodEvidence iface _ route implRoutes methRoutes)) =
  let routed = requireMethodRoute name iface route
  let (narrowed, fwdReqs) =
    methodAtNarrow env (narrowToIface iface (lookupEnv env name)) routed
  applyMethodDicts env name routed narrowed fwdReqs implRoutes methRoutes
ceval env (CDict name routes) = applyDicts env (lookupEnv env name) routes
ceval env (CStatic e) = ceval env e

cevalField : EvalEnv (Value e) -> CField -> <e> (String, Value e)
cevalField env (CField k _ e) = (k, ceval env e)

litValue : Lit -> Value e
litValue (LInt n) = VInt n
litValue (LByte n) = VInt n
litValue (LFloat f) = VFloat f
litValue (LU64 hi lo) = VU64 hi lo
litValue (LI64 hi lo) = VI64 hi lo
litValue (LString s) = VString s
litValue (LChar c) = VChar c
litValue (LBool b) = VBool b
litValue LUnit = VUnit

cevalBinPrim : String -> String -> Value e -> Value e -> Value e
cevalBinPrim "::" _ l r = consVal l r
cevalBinPrim "++" _ l r = appendVal l r
cevalBinPrim op tag l r = evalArithAt tag op l r

cevalIf : EvalEnv (Value e) -> Value e -> CExpr -> CExpr -> <e> Value e
cevalIf env (VBool True) t _ = ceval env t
cevalIf env (VCon "True" []) t _ = ceval env t
cevalIf env (VBool False) _ e = ceval env e
cevalIf env (VCon "False" []) _ e = ceval env e
cevalIf _ _ _ _ = panic "if condition is not a Bool"

cevalMatch : EvalEnv (Value e) -> Value e -> List CArm -> <e> Value e
cevalMatch env sv arms = cevalMatchFrom env sv arms arms

-- [rest] is the arms still to try; [arms] is the whole list, which an or-pattern
-- candidate's body index points into.
cevalMatchFrom : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  List CArm ->
  <e> Value e
cevalMatchFrom env sv arms rest0 = go rest0
  where
    go [] = panic "no matching clause in match"
    go (arm :: rest) = match cArmParts arms arm
      Some (ArmParts pat guards body) => match matchPat pat sv
        None => go rest
        Some binds => match cevalGuards (extendEnv env binds) guards
          Some env2 => ceval env2 body
          None => go rest
      None => panic "core_ir match: or-pattern candidate names no arm"

data ArmParts = ArmParts Pat (List CGuard) CExpr

-- An arm's pattern, guards and body; a `CArmAlt` candidate's body is the one its
-- index names in [arms].
cArmParts : List CArm -> CArm -> Option ArmParts
cArmParts _ (CArm pat guards body) = Some (ArmParts pat guards body)
cArmParts arms (CArmAlt pat guards owner) = match nthArm arms owner
  Some (CArm _ _ body) => Some (ArmParts pat guards body)
  _ => None

cevalGuards : EvalEnv (Value e) -> List CGuard -> <e> Option (EvalEnv (Value e))
cevalGuards env [] = Some env
cevalGuards env ((CGBool g) :: qs) = match ceval env g
  VBool True => cevalGuards env qs
  VCon "True" [] => cevalGuards env qs
  _ => None
cevalGuards env ((CGBind p e) :: qs) = match matchPat p (ceval env e)
  Some b => cevalGuards (extendEnv env b) qs
  None => None

-- ── decision-tree match evaluation (§2.1) ──────────────────────────────────
-- Walk the compiled CTree against the scrutinee value, testing each field's
-- head once and routing to the selected arm — the same result cevalMatch's
-- ordered arms compute, with the per-clause re-tests collapsed into one tree.
-- `root` is the whole scrutinee (kept for the leaf re-match that recovers
-- bindings + runs guards); `occs` is the live column values (the matrix
-- columns), starting as just [root] and expanding into a constructor's fields
-- as the tree descends — kept in lockstep with the lowering's specialization.
cevalDecision : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  CTree ->
  <e> Value e
cevalDecision env root arms tree = cevalTree env root arms [root] tree

cevalTree : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  List (Value e) ->
  CTree ->
  <e> Value e
cevalTree env root arms occs0 tree0 = go occs0 tree0
  where
    -- a refutable `let` reaches here only through a lowering that keeps its decision
    go _ (CTFail (LetRefuted _)) = panic "let pattern match failure"
    go _ (CTFail (NoArm _)) = panic "no matching clause in match"
    go _ (CTFail (VariantMiss site con)) = variantUpdateMiss site con
    go _ (CTLeaf i) = cevalArm env root arms i
    go occs (CTGuard i fail) = cevalGuardedArm env root arms occs i fail
    go occs (CTDrop sub) = go (cOccsTail occs) sub
    go occs (CTSwitch branches dft) =
      cevalSwitch env root arms occs branches dft

cOccsTail : List (Value e) -> List (Value e)
cOccsTail [] = []
cOccsTail (_ :: xs) = xs

-- a terminal leaf: re-match the selected arm's ORIGINAL pattern against the
-- whole scrutinee (guaranteed to match — the tree path implies it) to recover
-- its variable bindings, then evaluate its body.
cevalArm : EvalEnv (Value e) -> Value e -> List CArm -> Int -> <e> Value e
cevalArm env root arms i = match nthArmParts arms i
  Some (ArmParts pat _ body) => cevalArmBody env root pat body
  None => panic "core_ir decision tree: arm index out of range"

nthArmParts : List CArm -> Int -> Option ArmParts
nthArmParts arms i = do
  arm <- nthArm arms i
  cArmParts arms arm

cevalArmBody : EvalEnv (Value e) -> Value e -> Pat -> CExpr -> <e> Value e
cevalArmBody env root pat body = match matchPat pat root
  Some binds => ceval (extendEnv env binds) body
  None => panic "core_ir decision tree: leaf pattern did not match scrutinee"

-- a guarded leaf: re-match for bindings, run the guards; on success eval the
-- body, on failure resume the ordered semantics via the `fail` subtree (at the
-- current column context, so its switches read the same live sub-values).
cevalGuardedArm : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  List (Value e) ->
  Int ->
  CTree ->
  <e> Value e
cevalGuardedArm env root arms occs i fail = match nthArmParts arms i
  Some (ArmParts pat guards body) =>
    cevalGuardedBody env root arms occs pat guards body fail
  None => panic "core_ir decision tree: guarded arm index out of range"

-- `None` from matchPat is a fall-through, not a panic: PRng/PRec arms
-- canonicalize to PWild in the matrix (so the tree may route to them), but
-- matchPat tests the ORIGINAL pattern, which can legitimately fail (e.g. a
-- value out of range, or a record missing a required field).  The fall-through
-- resumes the ordered semantics via the `fail` subtree, exactly as cevalMatch's
-- sequential arm-by-arm search would.  For non-PRng/PRec arms the tree
-- guarantees the pattern matches, so None is unreachable there.
cevalGuardedBody : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  List (Value e) ->
  Pat ->
  List CGuard ->
  CExpr ->
  CTree ->
  <e> Value e
cevalGuardedBody env root arms occs pat guards body fail =
  match matchPat pat root
    None => cevalTree env root arms occs fail
    Some binds => match cevalGuards (extendEnv env binds) guards
      Some env2 => ceval env2 body
      None => cevalTree env root arms occs fail

-- a switch: the head occurrence (column 0) is `occs`'s head; try each branch's
-- head against it (constructors/literals are disjoint, so the first match is
-- THE match), descending into the matched head's fields ++ the remaining
-- columns; if none match, the default branch drops the head column.
cevalSwitch : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  List (Value e) ->
  List CTBranch ->
  CTree ->
  <e> Value e
cevalSwitch env root arms [] _branches dft = cevalTree env root arms [] dft
cevalSwitch env root arms (v :: rest) branches dft =
  cevalSwitchOn env root arms v rest branches dft

cevalSwitchOn : EvalEnv (Value e) ->
  Value e ->
  List CArm ->
  Value e ->
  List (Value e) ->
  List CTBranch ->
  CTree ->
  <e> Value e
cevalSwitchOn env root arms v rest branches0 dft = go branches0
  where
    go [] = cevalTree env root arms rest dft
    go ((CTBranch head sub) :: more) = match headExtract head v
      Some subs => cevalTree env root arms (subs ++ rest) sub
      None => go more

-- test a head against a value, returning its decomposed sub-values when it
-- matches.  Reuses matchPat (with fresh binders) for BOTH the test and the
-- field extraction, so list/tuple/bool/unit value shapes need no special code.
headExtract : CHead -> Value e -> Option (List (Value e))
headExtract (HCon c a) v = extractWith (PCon c OriginUnresolved (cBinders a)) v
headExtract (HTuple n) v = extractWith (PTuple (cBinders n)) v
headExtract HCons v =
  extractWith
    (PCons (PVar "$d0" unplaced noBinderId) (PVar "$d1" unplaced noBinderId))
    v
headExtract HNil v = extractWith (PList []) v
headExtract HUnit v = extractWith (PLit LUnit) v
headExtract (HLit l) v = extractWith (PLit l) v

extractWith : Pat -> Value e -> Option (List (Value e))
extractWith p v = map (map snd) (matchPat p v)

-- `a` fresh binder patterns ($d0, $d1, …); matchPats binds them left-to-right,
-- so `map snd` recovers the constructor's fields in order.  The names are
-- discarded, so collisions are harmless.
cBinders : Int -> List Pat
cBinders n = cBindersGo 0 n

cBindersGo : Int -> Int -> List Pat
cBindersGo i n
  | i >= n = []
  | otherwise =
    PVar ("$d" ++ intToString i) unplaced noBinderId :: cBindersGo (i + 1) n

nthArm : List CArm -> Int -> Option CArm
-- Intentional cross-file duplicate of llvm_emit.mdk's copy. This interpreter is
-- the oracle the native backend is differenced against; sharing a helper with it
-- would let one defect move both arms of the differential in step, which is the
-- one failure mode the engine-agreement gates cannot see.
-- lint-disable-next-line rule-duplicate-body
nthArm (a :: _) 0 = Some a
nthArm (_ :: rest) n = nthArm rest (n - 1)
nthArm [] _ = None

cevalRecLet : EvalEnv (Value e) -> String -> CExpr -> CExpr -> <e> Value e
cevalRecLet env f e1 e2 =
  let cell = Ref VUnit
  let recEnv = pushFrame env [(f, cell)]
  let v = ceval recEnv e1
  cell := v
  ceval recEnv e2

cevalLet : EvalEnv (Value e) -> Pat -> CExpr -> CExpr -> <e> Value e
cevalLet env pat e1 e2 = match matchPat pat (ceval env e1)
  None => panic "let pattern match failure"
  Some binds => ceval (extendEnv env binds) e2

-- ── bare sequential blocks (function-body `let` sequences, imperative IO) ───
-- Mirrors eval.mdk's evalBlock: a block ending in a `let` yields VUnit; ending
-- in an expr yields that expr.  (Mutable-cell `let mut` / Ref rebinding via
-- DoAssign is carried for slice 3; slice-1 fixtures use only let + expr.)
cevalBlock : EvalEnv (Value e) -> List CStmt -> <e> Value e
cevalBlock _ [] = VUnit
cevalBlock env [CSExpr e] = ceval env e
cevalBlock env [CSLet True (PVar f _ _) e] =
  let _ = cBlockRecEnv env f e
  VUnit
cevalBlock env [CSLet _ pat e] = cBlockLetLast env pat e
cevalBlock env ((CSExpr e) :: rest) =
  let _ = ceval env e
  cevalBlock env rest
cevalBlock env ((CSLet True (PVar f _ _) e) :: rest) =
  cevalBlock (cBlockRecEnv env f e) rest
cevalBlock env ((CSLet _ pat e) :: rest) = cBlockLet env pat e rest
cevalBlock env [CSAssign _ e] =
  let _ = ceval env e
  VUnit
cevalBlock env ((CSAssign x e) :: rest) =
  cevalBlock (extendEnv env [(x, ceval env e)]) rest

-- A recursive block binding sees itself, exactly as `cevalRecLet` does for an
-- expression `let rec`.
cBlockRecEnv : EvalEnv (Value e) -> String -> CExpr -> <e> EvalEnv (Value e)
cBlockRecEnv env f e =
  let cell = Ref VUnit
  let recEnv = pushFrame env [(f, cell)]
  cell := ceval recEnv e
  recEnv

cBlockLetLast : EvalEnv (Value e) -> Pat -> CExpr -> <e> Value e
cBlockLetLast env pat e = match matchPat pat (ceval env e)
  None => panic "let pattern match failure in block"
  Some _ => VUnit

cBlockLet : EvalEnv (Value e) -> Pat -> CExpr -> List CStmt -> <e> Value e
cBlockLet env pat e rest = match matchPat pat (ceval env e)
  None => panic "let pattern match failure in block"
  Some binds => cevalBlock (extendEnv env binds) rest

-- ── let-groups (where / mutually-recursive coalesced bindings) ─────────────
cevalLetGroup : EvalEnv (Value e) -> List CBind -> CExpr -> <e> Value e
cevalLetGroup env binds body =
  let cells = map cBindCell binds
  let env2 = pushFrame env cells
  cInstallGroup env2 cells binds
  ceval env2 body

cBindCell : CBind -> (String, Ref (Value e))
cBindCell (CBind name _ _ _) = (name, Ref VUnit)

cInstallGroup : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  List CBind ->
  <e> Unit
cInstallGroup env cells binds0 = go binds0
  where
    go [] = ()
    go ((CBind name clauses _ _) :: rest) =
      findCell cells name := cGroupValue env clauses
      go rest

-- let-group binding value: a nullary single clause is eager (recursive let);
-- multi-clause coalesces into a VMulti dispatched by arg pattern + fall-through.
cGroupValue : EvalEnv (Value e) -> List CClause -> <e> Value e
cGroupValue env [CClause pats body]
  | isNullary pats = ceval env body
  | otherwise = cClauseClosure env (CClause pats body)
cGroupValue env clauses = VMulti (map (cClauseClosure env) clauses)

cClauseClosure : EvalEnv (Value e) -> CClause -> Value e
cClauseClosure env (CClause pats body) = VClosureF env pats (e => ceval e body)

-- ── program driver ─────────────────────────────────────────────────────────
-- Mirror of eval.mdk's single-program path, but installs Core IR groups.  A nullary
-- top-level binding is a value: its cell is uninitialised until the initialisers
-- run, in the carried order, after every cell is installed.
-- Not exported: it installs no dispatch tables, so a caller would silently run
-- without the method reqCounts.  `cevalMainOf`, `cevalOutputOf` and `cevalModules`
-- are the ways in.
--
-- The one frame also holds what [decls]' imports bind, against that frame's own
-- cells as core's surface (`moduleCoreExports`): a program that carries the
-- prelude reaches it through desugar's `import core as $core` like any module.
cevalProgram : ProgramFacts ->
  List Decl ->
  CProgram ->
  <e> List (String, Value e)
cevalProgram facts decls (CProgram groups ctorArs ctorToType implEntries _ _) =
  ctorToTypeRef := ctorToType
  let ctors = map ctorBinding ctorArs
  let externs = externBindings ()
  let bound = externs ++ externAliases (n => contains n cellExterns) externs
  let allNames =
    map fst boolSeeds
      ++ map fst bound
      ++ map fst ctors
      ++ map cBindName groups
      ++ cImplMethodNames implEntries
  let cells = map (n => (n, Ref VUnit)) allNames
  let imports =
    importFrameOf
      (moduleCoreExports (CoreWithin (ModExports [] [])) cells decls)
      []
      decls
  let frame = indexedFrame (cells ++ imports)
  let env = EvalEnv facts [frame]
  installFrameConsts frame boolSeeds
  installFrameConsts frame bound
  installFrameConsts frame ctors
  installFrameConsts
    frame
    (coalesceImpls (flatMap (cImplEntryValues env) implEntries))
  cInstallTopGroups env cells groups
  initScope (oneModuleFacts facts [] "") False "" (cInits env cells groups)
  map cellResult cells
-- impls install BEFORE groups so a nullary group's initialiser can already see
-- the dispatch tables.

ctorBinding : (String, Int) -> (String, Value e)
ctorBinding (name, arity) = (name, makeCtor name arity)

-- ── typeclass impl installation (slice 5) ──────────────────────────────────
-- Turn each lowered CImplEntry into the same (name, (score, Value)) eval.mdk's
-- declImplEntries produces, then `coalesceImpls` (reused) sorts by specificity
-- and folds same-named candidates into one VMulti — the arg-tag-dispatched value
-- the AST walker installs.  The only difference from eval.mdk is the closure
-- body runs `ceval` over a `CExpr` instead of `eval` over an `Expr`.
cImplMethodNames : List CImplEntry -> List String
cImplMethodNames entries = dedup (flatMap cImplEntryNames entries)

cImplEntryNames : CImplEntry -> List String
cImplEntryNames (CImplEntry n _ _ _) = [n]

-- An inherited default's per-instance entry installs exactly as a supplied method
-- does: tagged with the instance's head and key, so dispatch reaches it the same way.
cImplEntryValue : EvalEnv (Value e) -> CImplEntry -> (String, (Int, Value e))
cImplEntryValue env (CImplEntry name score _ body) =
  (name, (score, cImplBodyValue env body))

cImplEntryValues : EvalEnv (Value e) ->
  CImplEntry ->
  List (String, (Int, Value e))
cImplEntryValues env ent = [cImplEntryValue env ent]

cImplBodyValue : EvalEnv (Value e) -> CImplBody -> Value e
cImplBodyValue env (CImplTagged tag key _ _ positions pats body) =
  VTypedImpl tag key positions 0 (cImplMethodValue env pats body)
cImplBodyValue env (CImplDefault _ tag key _ positions pats body) =
  VTypedImpl tag key positions 0 (cImplMethodValue env pats body)

-- A no-param impl/default body is a VThunk, evaluated at each occurrence (mirrors
-- eval.mdk's implMethodValue).
cImplMethodValue : EvalEnv (Value e) -> List Pat -> CExpr -> Value e
cImplMethodValue env [] body = VThunk (_ => ceval env body)
cImplMethodValue env pats body = VClosureF env pats (e => ceval e body)

cevalArgs : EvalEnv (Value e) -> List CExpr -> <e> List (Value e)
cevalArgs _ [] = []
cevalArgs env (a :: rest) =
  let v = ceval env a
  v :: cevalArgs env rest

cBindName : CBind -> String
cBindName (CBind n _ _ _) = n

cInstallTopGroups : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  List CBind ->
  <e> Unit
cInstallTopGroups env cells binds0 = go binds0
  where
    go [] = ()
    go ((CBind n clauses _ _) :: rest) =
      findCell cells n := cTopGroupValue env n clauses
      go rest

cTopGroupValue : EvalEnv (Value e) -> String -> List CClause -> Value e
cTopGroupValue env name [CClause pats body]
  | isNullary pats =
    if name == "main" then VThunk (_ => ceval env body) else VUninit
  | otherwise = VClosureF env pats (e => ceval e body)
cTopGroupValue env _ clauses = VMulti (map (cClauseClosure env) clauses)

-- A value group: one clause, no parameters, not `main` (never initialised, I4).
cValueBody : CBind -> Option CExpr
cValueBody (CBind n [CClause pats body] _ _)
  | isNullary pats && n /= "main" = Some body
cValueBody _ = None

-- The initialisers of [binds]' values, each writing into its cell of [cells].
cInits : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  List CBind ->
  List (String, (Ref (Value e), Unit -> <e> Value e))
cInits env cells binds =
  filterMap
    (b =>
      map
        (body =>
          (cBindName b, (findCell cells (cBindName b), _ => ceval env body)))
        (cValueBody b))
    binds

-- ── entry point (pure-value path, diffed via pp_value of `main`) ───────────
cevalMain : ProgramFacts -> List Decl -> CProgram -> String
cevalMain facts decls prog =
  match lookupBinding "main" (cevalProgram facts decls prog)
    Some v => ppValue (force v)
    None => panic "core_ir eval: no `main` binding"

-- Run the Core IR program for its OUTPUT (forcing `main`, whose IO side-effects
-- append to eval.mdk's outputChunks) and return the captured stdout — the Core-IR
-- analog of eval.mdk's evalOutput, for the typed / run corpora that diff stdout
-- (=== EVAL === goldens) rather than pp_value of `main`.
cevalOutput : ProgramFacts -> List Decl -> CProgram -> String
cevalOutput facts decls prog =
  resetOutput ()
  let binds = cevalProgram facts decls prog
  let _ = cRunMainForEffect binds
  readOutput ()

cRunMainForEffect : List (String, Value e) -> <e> Value e
cRunMainForEffect binds = match lookupBinding "main" binds
  Some v => force v
  None => VUnit

-- ── the single-program driver seam (#1954) ────────────────────────────────────
-- `eval.ctorFieldOrdersRef` and the method reqCount tables are INTERPRETER state, not
-- lowering state: only the tree-walking record machinery and `applyMethodDicts`
-- read them (the backends read `declaredRecordFieldOrders` and carry their own
-- counts), so lowering has no business installing them.  `cevalModules` already
-- seeds them for the multi-module path; these two wrappers are the single-program
-- analog, so every `ceval*` entry point gets the tables from an INTERPRETER driver
-- rather than as a side effect of lowering.  Without the reqCount tables every
-- reqCount lookup answers None and the dict-forwarding fix of #413 is inert (`impl S
-- (List a) requires S a where s _ = 2` panics "applied non-function: 2").
-- Callers pass the SAME facts and decl list they lowered — the post-`elaborate*` list
-- for the elaborated corpora and the post-`annotateProgram` list for the untyped
-- ones, not the raw parameters.
export
cevalMainOf : ProgramFacts -> List Decl -> CProgram -> String
cevalMainOf facts decls prog =
  installCtorFieldOrders decls
  installMethodTables facts decls
  cevalMain facts decls prog

export
cevalOutputOf : ProgramFacts -> List Decl -> CProgram -> String
cevalOutputOf facts decls prog =
  installCtorFieldOrders decls
  installMethodTables facts decls
  cevalOutput facts decls prog

installMethodTables : ProgramFacts -> List Decl -> Unit
installMethodTables facts decls =
  let _ = installDispatchTables facts.pfDispositions decls
  ()

-- ── multi-module evaluation (per-module Core-IR frames over a shared global) ──
-- The Core-IR analog of eval.mdk's evalModulesWith — the loader-driven path that runs
-- the compiler's own module graph through the Core IR.  Structure mirrors the AST
-- evalModulesWith EXACTLY: the prelude (core) installs GLOBALLY (all its names
-- global); each loaded module's top-level groups are LOCAL, so same-named
-- functions across modules stay isolated (Phase 110); ctors and impl methods
-- coalesce GLOBALLY into one coherent VMulti per interface method.  Modules arrive
-- dependency-first (loader order); a module's `import`s resolve to the exporting
-- module's cells.  Every module's cells are installed first, then each module's
-- values are initialised in the carried order, the prelude first.
--
-- The only Core-IR-specific work vs evalModulesWith is the LOWERING: each module's
-- groups lower to `CBind`s (installed via cInstallTopGroups's ceval-closures) and
-- its impls lower to `CImplEntry`s against the JOINT dispatch table built from
-- ALL decls (an impl in one module for a prelude interface needs the prelude's
-- dispatch positions).  The value-agnostic import-frame machinery (importFrameOf /
-- moduleExports — they thread only cells + DUse paths, never Values) is reused
-- verbatim from eval.mdk.  Reads the program's `ProgramFacts` (dispositions and evidence) the way
-- `evalModulesWith` does, so its dispatch is as typed as the facts it is handed.
-- parameterized over the value type (v := Value e), like eval.mdk's ModInfo —
-- see the kind-inference note on `Value`
data CModInfo v =
  CModInfo String (List Decl) (List CBind) (List CImplEntry) (List (String, Ref v)) (EvalEnv v)

-- [T-EVAL-LOCKSTEP] [facts] is the program's `ProgramFacts`, read as
-- `evalModulesWith` reads it: its dispositions select the inherited defaults, and
-- the lowering of every group and impl reads its evidence.
export
cevalModules : ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  <e> List (String, Value e)
cevalModules facts preludeDecls0 modules0 =
  -- #1292: the Core-IR half of the ctor-collision rename -- the
  -- mechanism and the parity argument are written out once, on eval.mdk's
  -- `evalModulesWith`.  Must move with it: this driver seeds the SAME
  -- program-global `ctorToTypeRef`.
  let (mangledPrelude, mangledModules) =
    mangleCtorCollisions facts.pfSibling preludeDecls0 modules0
  let externs = externBindings ()
  let shadowed =
    catalogShadowedIn
      (mangledPrelude ++ flatMap snd mangledModules)
      (map fst externs)
  let preludeDecls = map (mapDecl (catalogRef shadowed)) mangledPrelude
  let modules =
    map ((m, ds) => (m, map (mapDecl (catalogRef shadowed)) ds)) mangledModules
  let moduleDecls = flatMap snd modules
  let allDecls = preludeDecls ++ moduleDecls
  let dispositions = facts.pfDispositions
  ctorToTypeRef := buildCtorToType allDecls
  installCtorFieldOrders allDecls
  ffiExternNamesRef := externDeclNamesOfDecls allDecls
  let disp = installDispatchTables dispositions allDecls
  let ctors = collectCtors allDecls
  let reqCounts = instanceReqCounts allDecls
  let arities = declaredMethodArities allDecls
  let preludeGroups = lowerGroupsWith facts preludeDecls
  let preludeImpls =
    lowerImplsWithFacts facts disp reqCounts arities dispositions preludeDecls
  -- S1-PRELUDE (a), #1497/#1492 — the Core-IR half of the evalModulesWith/cevalModules
  -- lockstep pair; the mechanism and the frame-count caveat are written out once, on
  -- eval.mdk's `preludeShadowNames`.
  let shadowNames = preludeShadowNames moduleDecls
  let preludeShared =
    filterList (b => not (contains (cBindName b) shadowNames)) preludeGroups
  let preludePrivate =
    filterList (b => contains (cBindName b) shadowNames) preludeGroups
  let globalNames =
    map fst boolSeeds
      ++ map fst externs
      ++ map fst ctors
      ++ implMethodNames allDecls
      ++ map cBindName preludeShared
  let globalCells = map (n => (n, Ref VUnit)) globalNames
  let globalFrame = indexedFrame globalCells
  let runtimeFrame =
    indexedFrame (runtimeCellsOf (externs ++ externAliases (_ => True) externs))
  let privateCells = map (cBindName >> (n => (n, Ref VUnit))) preludePrivate
  let globalEnv =
    EvalEnv facts (globalFramesWith privateCells globalFrame ++ [runtimeFrame])
  let mods =
    cBuildModInfos
      facts
      disp
      reqCounts
      arities
      globalFrame
      privateCells
      runtimeFrame
      (coreImportExports privateCells globalCells preludeDecls)
      []
      []
      modules
  let implEntries =
    flatMap (cImplEntryValues globalEnv) preludeImpls
      ++ flatMap cModImplValues mods
  installFrameConsts globalFrame boolSeeds
  installFrameConsts globalFrame externs
  installFrameConsts globalFrame ctors
  installFrameConsts globalFrame (coalesceImpls implEntries)
  cInstallTopGroups globalEnv globalCells preludeShared
  cInstallTopGroups globalEnv privateCells preludePrivate
  cInstallModGroups mods
  initScope
    facts
    True
    preludeModuleId
    (cInits globalEnv globalCells preludeShared
      ++ cInits globalEnv privateCells preludePrivate)
  each
    ((CModInfo mid _ cbinds _ cells menv) =>
      initScope facts False mid (cInits menv cells cbinds))
    mods
  cRootLocals mods

-- The catalog externs whose global cell a method dispatcher or a constructor
-- overwrites. A `CVar` carries no reference, so a catalog reference to one of
-- them, or one an import spells otherwise than the extern, is renamed to the
-- extern's own symbol before lowering, and only the runtime frame binds that
-- symbol: the Core-IR half of `eval`'s `ERef` arm.
catalogShadowedIn : List Decl -> List String -> OrdMap Unit
catalogShadowedIn decls externNames =
  let held =
    omFromNames (implMethodNames decls ++ map fst (collectCtors decls)) omEmpty
  omFromNames (filterList (n => omHasKey n held) externNames) omEmpty

catalogRef : OrdMap Unit -> Expr -> Expr
catalogRef shadowed (ERef x (Global (i@(Ident NsValue _ n))))
  | identModule i == "runtime" && (x /= n || omHasKey n shadowed) =
    ERef (runtimeExternSymbol n) (Global i)
catalogRef _ e = e

-- The externs lowered code may name by symbol, those [named] admits, each under
-- its symbol. A recursive local value's cell is made of two (`cellExterns`).
externAliases : (String -> Bool) ->
  List (String, Value e) ->
  List (String, Value e)
externAliases named externs =
  map
    ((n, v) => (runtimeExternSymbol n, v))
    (filterList ((n, _) => named n) externs)

-- pass 1: lower + allocate each module's local cells and build its env (imports
-- resolved against already-processed modules, since loader order is
-- dependency-first).  Mirror of eval.mdk's buildModInfos, lowering groups/impls.
-- The `globalCells`/`coreSurface` split is eval.mdk's, for eval.mdk's reason — see
-- `coreImportExports` there.
cBuildModInfos : ProgramFacts ->
  List MethodPositions ->
  OrdMap Int ->
  OrdMap Int ->
  EnvFrame (Value e) ->
  List (String, Ref (Value e)) ->
  EnvFrame (Value e) ->
  CoreSurface (Value e) ->
  List (String, ModExports (Value e)) ->
  List (String, ModExports (Value e)) ->
  List (String, List Decl) ->
  List (CModInfo (Value e))
cBuildModInfos facts disp reqCounts arities globalFrame privateCells runtimeFrame coreSurface fulls exportsMap mods =
  let go fullsSoFar exportsSoFar pending = match pending
    [] => []
    (mid, decls) :: rest =>
      let cbinds = lowerGroupsWith facts decls
      let cimpls =
        lowerImplsWithFacts
          facts
          disp
          reqCounts
          arities
          facts.pfDispositions
          decls
      -- A module's own constructors also live in its local frame (they stay in the
      -- shared global for by-name / `Type(..)` cross-module imports).  The local copy
      -- shadows the global, which is keyed by bare ctor name across every module, so
      -- two modules defining a same-named ctor at different arities (`map`'s arity-5
      -- `Bin` vs `set`'s arity-4 `Bin`) would otherwise construct via the other
      -- module's arity (E-NOT-A-FUNCTION).
      let modCtors = collectCtors decls
      let localCells =
        map (n => (n, Ref VUnit)) (map cBindName cbinds ++ map fst modCtors)
          ++ foreignCells mid decls
      let coreExports = moduleCoreExports coreSurface localCells decls
      let imports =
        importFrameOf
          coreExports
          (importsMapFor facts.pfSibling mid fullsSoFar exportsSoFar)
          decls
      let menv =
        EvalEnv
          facts
          ([indexedFrame localCells, indexedFrame imports]
            ++ moduleGlobalFrames privateCells globalFrame decls
            ++ [runtimeFrame])
      -- IMPORT ALIASING (these two module drivers are parallel and their frame
      -- semantics must move in lockstep): a module also exports the
      -- interface/impl METHODS it declares, bound to the SAME global (coalesced-dispatcher)
      -- cell.  Methods are global-by-name and so appear in no module's localCells; without
      -- this, an ALIASED method import binds to nothing, while an un-aliased one silently
      -- works by falling through to the global frame under its unchanged name.
      -- `T(..)` CTOR EXPANSION (same lockstep rule):
      -- the type→ctors index rides WITH the cells in one `ModExports` so an importing
      -- module's `import m.{T(..)}` binds m's own constructor cells instead of falling
      -- through to the bare-name global frame, which every module's ctors share.
      let exportsUnder =
        v =>
          moduleExports v coreExports exportsSoFar globalFrame localCells decls
      CModInfo mid decls cbinds cimpls localCells menv
        :: go
          (withSubjectFull
            facts.pfSibling
            mid
            (exportsUnder FullView)
            fullsSoFar)
          ((mid, exportsUnder ExportedView) :: exportsSoFar)
          rest
  go fulls exportsMap mods

-- a module's impl methods / interface defaults close over ITS env but coalesce
-- into the shared global VMulti (mirror of eval.mdk's modImplEntries)
cModImplValues : CModInfo (Value e) -> <e> List (String, (Int, Value e))
cModImplValues (CModInfo _ _ _ cimpls _ menv) =
  flatMap (cImplEntryValues menv) cimpls

-- pass 2: install each module's groups into its own cells (its env)
cInstallModGroups : List (CModInfo (Value e)) -> <e> Unit
cInstallModGroups [] = ()
cInstallModGroups ((CModInfo _ decls cbinds _ cells menv) :: rest) =
  cInstallTopGroups menv cells cbinds
  -- P0-9: install this module's own ctor values into its local cells (allocated
  -- in cBuildModInfos), so map/set construct their own arity-correct `Bin`/`Tip`.
  let _ = match menv
    EvalEnv _ (localFrame :: _) =>
      installFrameConsts localFrame (collectCtors decls)
    _ => panic "module environment has no local frame"
  cInstallModGroups rest

-- the root module is last in dependency order; its locals hold `main`
cRootLocals : List (CModInfo (Value e)) -> <e> List (String, Value e)
cRootLocals [] = []
cRootLocals [CModInfo _ _ _ _ cells _] = map cellResult cells
cRootLocals (_ :: rest) = cRootLocals rest

-- Run a multi-module Core-IR program for its OUTPUT (the loader-driven analog of
-- cevalOutput): evaluate every module in dependency order, force the root module's
-- `main` for its IO side-effects, return the captured stdout.  Untyped programs
-- only: no evidence, no dispositions, no binders.  A typed program uses
-- `cevalModulesOutputFacts`.
export
cevalModulesOutput : List Decl -> List (String, List Decl) -> String
cevalModulesOutput preludeDecls modules =
  cevalModulesOutputFacts emptyFacts preludeDecls modules

export
cevalModulesOutputFacts : ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  String
cevalModulesOutputFacts facts preludeDecls modules =
  resetOutput ()
  let binds = cevalModules facts preludeDecls modules
  let _ = cRunMainForEffect binds
  readOutput ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "TyConOrigin" true) (mem "Lit" true) (mem "Pat" true) (mem "Addr" true) (mem "Decl" false) (mem "Expr" true) (mem "NameRef" true) (mem "Ident" true) (mem "Ns" true) (mem "Loc" true) (mem "noBinderId" false) (mem "identModule" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapDecl" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CProgram" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerGroupsWith" false) (mem "lowerImplsWithFacts" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "instanceReqCounts" false) (mem "declaredMethodArities" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "cellExterns" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "emptyFacts" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "contains" false) (mem "filterList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisions" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" false) (mem "buildCtorToType" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" false) (mem "force" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "makeCtor" false) (mem "boolSeeds" false) (mem "ctorToTypeRef" false) (mem "collectCtors" false) (mem "installCtorFieldOrders" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "env") ((mem "indexedFrame" false) (mem "lookupEnv" false) (mem "extendEnv" false) (mem "pushFrame" false) (mem "findCell" false) (mem "startsWithAt" false) (mem "installFrameConsts" false) (mem "cellResult" false) (mem "lookupBinding" false) (mem "runtimeCellsOf" false) (mem "ffiExternNamesRef" false) (mem "externDeclNamesOfDecls" false))))
(DUse false (UseGroup ("eval" "patterns") ((mem "matchPat" false))))
(DUse false (UseGroup ("eval" "records") ((mem "evalRecordUpdate" false) (mem "recordCreateValue" false) (mem "evalValueField" false) (mem "evalField" false) (mem "evalVariantUpdate" false) (mem "variantUpdateMiss" false))))
(DUse false (UseGroup ("eval" "operators") ((mem "evalArithAt" false) (mem "evalUnopAt" false) (mem "consVal" false) (mem "appendVal" false) (mem "evalRange" false) (mem "rangeListMk" false) (mem "rangeArrayMk" false))))
(DUse false (UseGroup ("eval" "clauses") ((mem "isNullary" false))))
(DUse false (UseGroup ("eval" "dispatch") ((mem "narrowToIface" false))))
(DUse false (UseGroup ("eval" "dict_params") ((mem "installDispatchTables" false))))
(DUse false (UseGroup ("eval" "dicts") ((mem "methodAtNarrow" false) (mem "requireMethodRoute" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "applyDicts" false) (mem "applyMethodDicts" false) (mem "applyValues" false))))
(DUse false (UseGroup ("eval" "impls") ((mem "coalesceImpls" false) (mem "implMethodNames" false))))
(DUse false (UseGroup ("eval" "top_groups") ((mem "oneModuleFacts" false) (mem "initScope" false))))
(DUse false (UseGroup ("eval" "module_frames") ((mem "moduleExports" false) (mem "importsMapFor" false) (mem "withSubjectFull" false) (mem "importFrameOf" false) (mem "ModExports" true) (mem "preludeShadowNames" false) (mem "globalFramesWith" false) (mem "moduleGlobalFrames" false) (mem "coreImportExports" false) (mem "moduleCoreExports" false) (mem "CoreSurface" true) (mem "foreignCells" false))))
(DUse false (UseGroup ("eval" "output") ((mem "readOutput" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "externBindings" false))))
(DTypeSig true "ceval" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "ceval" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litValue") (EVar "l")))
(DFunDef false "ceval" ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CApp" (PAs "f" (POr (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (PVar "args") PWild)) (EBlock (DoLet false false (PVar "vs") (EApp (EApp (EVar "cevalArgs") (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "applyValues") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "f"))) (EVar "vs")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBlock (DoLet false false (PVar "fv") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "applyValues") (EVar "fv")) (EApp (EApp (EVar "cevalArgs") (EVar "env")) (EVar "args"))))))
(DFunDef false "ceval" ((PVar "env") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CLet" (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "cevalRecLet") (EVar "env")) (EVar "f")) (EVar "e1")) (EVar "e2")))
(DFunDef false "ceval" ((PVar "env") (PCon "CLet" PWild (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "cevalLet") (EVar "env")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "ceval" ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "cevalLetGroup") (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "ceval" ((PVar "env") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "cevalMatch") (EVar "env")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "ceval" ((PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EApp (EVar "cevalDecision") (EVar "env")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "scrut"))) (EVar "arms")) (EVar "tree")))
(DFunDef false "ceval" ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "cevalIf") (EVar "env")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "c"))) (EVar "t")) (EVar "e")))
(DFunDef false "ceval" ((PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EApp (EApp (EApp (EApp (EVar "cevalBinPrim") (EVar "op")) (EVar "tag")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "r"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CUnOp" (PVar "op") (PVar "e") PWild (PVar "loc"))) (EApp (EApp (EApp (EVar "evalUnopAt") (EVar "loc")) (EVar "op")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CTuple" (PVar "es"))) (EApp (EVar "VTuple") (EApp (EApp (EVar "map") (EApp (EVar "ceval") (EVar "env"))) (EVar "es"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CList" (PVar "es"))) (EApp (EVar "VList") (EApp (EApp (EVar "map") (EApp (EVar "ceval") (EVar "env"))) (EVar "es"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "cevalBlock") (EVar "env")) (EVar "stmts")))
(DFunDef false "ceval" ((PVar "env") (PCon "CArray" (PVar "es"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EVar "ceval") (EVar "env"))) (EVar "es")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "recordCreateValue") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "cevalField") (EVar "env"))) (EVar "fields"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EVar "evalRecordUpdate") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "cevalField") (EVar "env"))) (EVar "fields"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "evalVariantUpdate") (EVar "con")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "cevalField") (EVar "env"))) (EVar "fields"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CFieldAccess" (PVar "e") (PLit (LString "value")) PWild PWild)) (EApp (EVar "evalValueField") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CFieldAccess" (PVar "e") (PVar "field") PWild PWild)) (EApp (EApp (EVar "evalField") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (EVar "field")))
(DFunDef false "ceval" ((PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeListMk")))
(DFunDef false "ceval" ((PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeArrayMk")))
(DFunDef false "ceval" ((PVar "env") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") PWild (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EBlock (DoLet false false (PVar "routed") (EApp (EApp (EApp (EVar "requireMethodRoute") (EVar "name")) (EVar "iface")) (EVar "route"))) (DoLet false false (PTuple (PVar "narrowed") (PVar "fwdReqs")) (EApp (EApp (EApp (EVar "methodAtNarrow") (EVar "env")) (EApp (EApp (EVar "narrowToIface") (EVar "iface")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name")))) (EVar "routed"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyMethodDicts") (EVar "env")) (EVar "name")) (EVar "routed")) (EVar "narrowed")) (EVar "fwdReqs")) (EVar "implRoutes")) (EVar "methRoutes")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name"))) (EVar "routes")))
(DFunDef false "ceval" ((PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DTypeSig false "cevalField" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CField") (TyEffect () (Some "e") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalField" ((PVar "env") (PCon "CField" (PVar "k") PWild (PVar "e"))) (ETuple (EVar "k") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))))
(DTypeSig false "litValue" (TyFun (TyCon "Lit") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "litValue" ((PCon "LInt" (PVar "n"))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "litValue" ((PCon "LByte" (PVar "n"))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "litValue" ((PCon "LFloat" (PVar "f"))) (EApp (EVar "VFloat") (EVar "f")))
(DFunDef false "litValue" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "litValue" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
(DFunDef false "litValue" ((PCon "LString" (PVar "s"))) (EApp (EVar "VString") (EVar "s")))
(DFunDef false "litValue" ((PCon "LChar" (PVar "c"))) (EApp (EVar "VChar") (EVar "c")))
(DFunDef false "litValue" ((PCon "LBool" (PVar "b"))) (EApp (EVar "VBool") (EVar "b")))
(DFunDef false "litValue" ((PCon "LUnit")) (EVar "VUnit"))
(DTypeSig false "cevalBinPrim" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalBinPrim" ((PLit (LString "::")) PWild (PVar "l") (PVar "r")) (EApp (EApp (EVar "consVal") (EVar "l")) (EVar "r")))
(DFunDef false "cevalBinPrim" ((PLit (LString "++")) PWild (PVar "l") (PVar "r")) (EApp (EApp (EVar "appendVal") (EVar "l")) (EVar "r")))
(DFunDef false "cevalBinPrim" ((PVar "op") (PVar "tag") (PVar "l") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "evalArithAt") (EVar "tag")) (EVar "op")) (EVar "l")) (EVar "r")))
(DTypeSig false "cevalIf" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VBool" (PCon "True")) (PVar "t") PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "t")))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VCon" (PLit (LString "True")) (PList)) (PVar "t") PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "t")))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VBool" (PCon "False")) PWild (PVar "e")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VCon" (PLit (LString "False")) (PList)) PWild (PVar "e")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DFunDef false "cevalIf" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "if condition is not a Bool"))))
(DTypeSig false "cevalMatch" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalMatch" ((PVar "env") (PVar "sv") (PVar "arms")) (EApp (EApp (EApp (EApp (EVar "cevalMatchFrom") (EVar "env")) (EVar "sv")) (EVar "arms")) (EVar "arms")))
(DTypeSig false "cevalMatchFrom" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalMatchFrom" ((PVar "env") (PVar "sv") (PVar "arms") (PVar "rest0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "panic") (ELit (LString "no matching clause in match")))) (clause ((PCons (PVar "arm") (PVar "rest"))) (EMatch (EApp (EApp (EVar "cArmParts") (EVar "arms")) (EVar "arm")) (arm (PCon "Some" (PCon "ArmParts" (PVar "pat") (PVar "guards") (PVar "body"))) () (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "sv")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "cevalGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "ceval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir match: or-pattern candidate names no arm")))))))) (EApp (EVar "go") (EVar "rest0"))))
(DData Private "ArmParts" () ((variant "ArmParts" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr")))) ())
(DTypeSig false "cArmParts" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "ArmParts")))))
(DFunDef false "cArmParts" (PWild (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "ArmParts") (EVar "pat")) (EVar "guards")) (EVar "body"))))
(DFunDef false "cArmParts" ((PVar "arms") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "owner")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "ArmParts") (EVar "pat")) (EVar "guards")) (EVar "body")))) (arm PWild () (EVar "None"))))
(DTypeSig false "cevalGuards" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalGuards" ((PVar "env") (PList)) (EApp (EVar "Some") (EVar "env")))
(DFunDef false "cevalGuards" ((PVar "env") (PCons (PCon "CGBool" (PVar "g")) (PVar "qs"))) (EMatch (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "g")) (arm (PCon "VBool" (PCon "True")) () (EApp (EApp (EVar "cevalGuards") (EVar "env")) (EVar "qs"))) (arm (PCon "VCon" (PLit (LString "True")) (PList)) () (EApp (EApp (EVar "cevalGuards") (EVar "env")) (EVar "qs"))) (arm PWild () (EVar "None"))))
(DFunDef false "cevalGuards" ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "qs"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "p")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "cevalGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "b"))) (EVar "qs"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "cevalDecision" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalDecision" ((PVar "env") (PVar "root") (PVar "arms") (PVar "tree")) (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EListLit (EVar "root"))) (EVar "tree")))
(DTypeSig false "cevalTree" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "cevalTree" ((PVar "env") (PVar "root") (PVar "arms") (PVar "occs0") (PVar "tree0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CTFail" (PCon "LetRefuted" PWild))) (EApp (EVar "panic") (ELit (LString "let pattern match failure")))) (clause (PWild (PCon "CTFail" (PCon "NoArm" PWild))) (EApp (EVar "panic") (ELit (LString "no matching clause in match")))) (clause (PWild (PCon "CTFail" (PCon "VariantMiss" (PVar "site") (PVar "con")))) (EApp (EApp (EVar "variantUpdateMiss") (EVar "site")) (EVar "con"))) (clause (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EApp (EVar "cevalArm") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "i"))) (clause ((PVar "occs") (PCon "CTGuard" (PVar "i") (PVar "fail"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalGuardedArm") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "i")) (EVar "fail"))) (clause ((PVar "occs") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "go") (EApp (EVar "cOccsTail") (EVar "occs"))) (EVar "sub"))) (clause ((PVar "occs") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalSwitch") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "branches")) (EVar "dft"))))) (EApp (EApp (EVar "go") (EVar "occs0")) (EVar "tree0"))))
(DTypeSig false "cOccsTail" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cOccsTail" ((PList)) (EListLit))
(DFunDef false "cOccsTail" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "cevalArm" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalArm" ((PVar "env") (PVar "root") (PVar "arms") (PVar "i")) (EMatch (EApp (EApp (EVar "nthArmParts") (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PCon "ArmParts" (PVar "pat") PWild (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "cevalArmBody") (EVar "env")) (EVar "root")) (EVar "pat")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir decision tree: arm index out of range"))))))
(DTypeSig false "nthArmParts" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ArmParts")))))
(DFunDef false "nthArmParts" ((PVar "arms") (PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "i"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "cArmParts") (EVar "arms")) (EVar "arm")))))
(DTypeSig false "cevalArmBody" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalArmBody" ((PVar "env") (PVar "root") (PVar "pat") (PVar "body")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "root")) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "ceval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir decision tree: leaf pattern did not match scrutinee"))))))
(DTypeSig false "cevalGuardedArm" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "cevalGuardedArm" ((PVar "env") (PVar "root") (PVar "arms") (PVar "occs") (PVar "i") (PVar "fail")) (EMatch (EApp (EApp (EVar "nthArmParts") (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PCon "ArmParts" (PVar "pat") (PVar "guards") (PVar "body"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalGuardedBody") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "pat")) (EVar "guards")) (EVar "body")) (EVar "fail"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir decision tree: guarded arm index out of range"))))))
(DTypeSig false "cevalGuardedBody" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "cevalGuardedBody" ((PVar "env") (PVar "root") (PVar "arms") (PVar "occs") (PVar "pat") (PVar "guards") (PVar "body") (PVar "fail")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "root")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "fail"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "cevalGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "ceval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "fail")))))))
(DTypeSig false "cevalSwitch" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "cevalSwitch" ((PVar "env") (PVar "root") (PVar "arms") (PList) (PVar "_branches") (PVar "dft")) (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EListLit)) (EVar "dft")))
(DFunDef false "cevalSwitch" ((PVar "env") (PVar "root") (PVar "arms") (PCons (PVar "v") (PVar "rest")) (PVar "branches") (PVar "dft")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalSwitchOn") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "v")) (EVar "rest")) (EVar "branches")) (EVar "dft")))
(DTypeSig false "cevalSwitchOn" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "cevalSwitchOn" ((PVar "env") (PVar "root") (PVar "arms") (PVar "v") (PVar "rest") (PVar "branches0") (PVar "dft")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "rest")) (EVar "dft"))) (clause ((PCons (PCon "CTBranch" (PVar "head") (PVar "sub")) (PVar "more"))) (EMatch (EApp (EApp (EVar "headExtract") (EVar "head")) (EVar "v")) (arm (PCon "Some" (PVar "subs")) () (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EBinOp "++" (EVar "subs") (EVar "rest"))) (EVar "sub"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "more"))))))) (EApp (EVar "go") (EVar "branches0"))))
(DTypeSig false "headExtract" (TyFun (TyCon "CHead") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "headExtract" ((PCon "HCon" (PVar "c") (PVar "a")) (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EVar "cBinders") (EVar "a")))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HTuple" (PVar "n")) (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PTuple") (EApp (EVar "cBinders") (EVar "n")))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HCons") (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EApp (EVar "PCons") (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$d0"))) (EVar "unplaced")) (EVar "noBinderId"))) (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$d1"))) (EVar "unplaced")) (EVar "noBinderId")))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HNil") (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PList") (EListLit))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HUnit") (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PLit") (EVar "LUnit"))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HLit" (PVar "l")) (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PLit") (EVar "l"))) (EVar "v")))
(DTypeSig false "extractWith" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "extractWith" ((PVar "p") (PVar "v")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "snd"))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v"))))
(DTypeSig false "cBinders" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "cBinders" ((PVar "n")) (EApp (EApp (EVar "cBindersGo") (ELit (LInt 0))) (EVar "n")))
(DTypeSig false "cBindersGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "cBindersGo" ((PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (ELit (LString "$d")) (EApp (EVar "intToString") (EVar "i")))) (EVar "unplaced")) (EVar "noBinderId")) (EApp (EApp (EVar "cBindersGo") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nthArm" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CArm")))))
(DFunDef false "nthArm" ((PCons (PVar "a") PWild) (PLit (LInt 0))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "nthArm" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "nthArm") (EVar "rest")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))
(DFunDef false "nthArm" ((PList) PWild) (EVar "None"))
(DTypeSig false "cevalRecLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalRecLet" ((PVar "env") (PVar "f") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "VUnit"))) (DoLet false false (PVar "recEnv") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "f") (EVar "cell"))))) (DoLet false false (PVar "v") (EApp (EApp (EVar "ceval") (EVar "recEnv")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "ceval") (EVar "recEnv")) (EVar "e2")))))
(DTypeSig false "cevalLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalLet" ((PVar "env") (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e1"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "let pattern match failure")))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "ceval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "e2")))))
(DTypeSig false "cevalBlock" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cevalBlock" (PWild (PList)) (EVar "VUnit"))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSLet" (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e")))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "cBlockRecEnv") (EVar "env")) (EVar "f")) (EVar "e"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSLet" PWild (PVar "pat") (PVar "e")))) (EApp (EApp (EApp (EVar "cBlockLetLast") (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "cevalBlock") (EVar "env")) (EVar "rest")))))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSLet" (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "cevalBlock") (EApp (EApp (EApp (EVar "cBlockRecEnv") (EVar "env")) (EVar "f")) (EVar "e"))) (EVar "rest")))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "cBlockLet") (EVar "env")) (EVar "pat")) (EVar "e")) (EVar "rest")))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSAssign" PWild (PVar "e")))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "cevalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EListLit (ETuple (EVar "x") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))))) (EVar "rest")))
(DTypeSig false "cBlockRecEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cBlockRecEnv" ((PVar "env") (PVar "f") (PVar "e")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "VUnit"))) (DoLet false false (PVar "recEnv") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "f") (EVar "cell"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ceval") (EVar "recEnv")) (EVar "e")))) (DoExpr (EVar "recEnv"))))
(DTypeSig false "cBlockLetLast" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cBlockLetLast" ((PVar "env") (PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "let pattern match failure in block")))) (arm (PCon "Some" PWild) () (EVar "VUnit"))))
(DTypeSig false "cBlockLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cBlockLet" ((PVar "env") (PVar "pat") (PVar "e") (PVar "rest")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "let pattern match failure in block")))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "cevalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "rest")))))
(DTypeSig false "cevalLetGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalLetGroup" ((PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "map") (EVar "cBindCell")) (EVar "binds"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "cInstallGroup") (EVar "env2")) (EVar "cells")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "ceval") (EVar "env2")) (EVar "body")))))
(DTypeSig false "cBindCell" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cBindCell" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "VUnit"))))
(DTypeSig false "cInstallGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "cInstallGroup" ((PVar "env") (PVar "cells") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "name"))) (EApp (EApp (EVar "cGroupValue") (EVar "env")) (EVar "clauses")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "binds0"))))
(DTypeSig false "cGroupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cGroupValue" ((PVar "env") (PList (PCon "CClause" (PVar "pats") (PVar "body")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body")) (EIf (EVar "otherwise") (EApp (EApp (EVar "cClauseClosure") (EVar "env")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "cGroupValue" ((PVar "env") (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EVar "map") (EApp (EVar "cClauseClosure") (EVar "env"))) (EVar "clauses"))))
(DTypeSig false "cClauseClosure" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CClause") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cClauseClosure" ((PVar "env") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))))
(DTypeSig false "cevalProgram" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "cevalProgram" ((PVar "facts") (PVar "decls") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorToType") (PVar "implEntries") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctorToTypeRef")) (EVar "ctorToType"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "map") (EVar "ctorBinding")) (EVar "ctorArs"))) (DoLet false false (PVar "externs") (EApp (EVar "externBindings") (ELit LUnit))) (DoLet false false (PVar "bound") (EBinOp "++" (EVar "externs") (EApp (EApp (EVar "externAliases") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "cellExterns")))) (EVar "externs")))) (DoLet false false (PVar "allNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "boolSeeds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bound"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ctors"))) (EApp (EApp (EVar "map") (EVar "cBindName")) (EVar "groups"))) (EApp (EVar "cImplMethodNames") (EVar "implEntries")))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EVar "allNames"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "importFrameOf") (EApp (EApp (EApp (EVar "moduleCoreExports") (EApp (EVar "CoreWithin") (EApp (EApp (EVar "ModExports") (EListLit)) (EListLit)))) (EVar "cells")) (EVar "decls"))) (EListLit)) (EVar "decls"))) (DoLet false false (PVar "frame") (EApp (EVar "indexedFrame") (EBinOp "++" (EVar "cells") (EVar "imports")))) (DoLet false false (PVar "env") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EVar "frame")))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EVar "boolSeeds"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EApp (EVar "coalesceImpls") (EApp (EApp (EVar "flatMap") (EApp (EVar "cImplEntryValues") (EVar "env"))) (EVar "implEntries"))))) (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "env")) (EVar "cells")) (EVar "groups"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "initScope") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EListLit)) (ELit (LString "")))) (EVar "False")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "cInits") (EVar "env")) (EVar "cells")) (EVar "groups")))) (DoExpr (EApp (EApp (EVar "map") (EVar "cellResult")) (EVar "cells")))))
(DTypeSig false "ctorBinding" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "ctorBinding" ((PTuple (PVar "name") (PVar "arity"))) (ETuple (EVar "name") (EApp (EApp (EVar "makeCtor") (EVar "name")) (EVar "arity"))))
(DTypeSig false "cImplMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cImplMethodNames" ((PVar "entries")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "cImplEntryNames")) (EVar "entries"))))
(DTypeSig false "cImplEntryNames" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cImplEntryNames" ((PCon "CImplEntry" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DTypeSig false "cImplEntryValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cImplEntryValue" ((PVar "env") (PCon "CImplEntry" (PVar "name") (PVar "score") PWild (PVar "body"))) (ETuple (EVar "name") (ETuple (EVar "score") (EApp (EApp (EVar "cImplBodyValue") (EVar "env")) (EVar "body")))))
(DTypeSig false "cImplEntryValues" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cImplEntryValues" ((PVar "env") (PVar "ent")) (EListLit (EApp (EApp (EVar "cImplEntryValue") (EVar "env")) (EVar "ent"))))
(DTypeSig false "cImplBodyValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CImplBody") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cImplBodyValue" ((PVar "env") (PCon "CImplTagged" (PVar "tag") (PVar "key") PWild PWild (PVar "positions") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "key")) (EVar "positions")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "cImplMethodValue") (EVar "env")) (EVar "pats")) (EVar "body"))))
(DFunDef false "cImplBodyValue" ((PVar "env") (PCon "CImplDefault" PWild (PVar "tag") (PVar "key") PWild (PVar "positions") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "key")) (EVar "positions")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "cImplMethodValue") (EVar "env")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "cImplMethodValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cImplMethodValue" ((PVar "env") (PList) (PVar "body")) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body")))))
(DFunDef false "cImplMethodValue" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))))
(DTypeSig false "cevalArgs" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalArgs" (PWild (PList)) (EListLit))
(DFunDef false "cevalArgs" ((PVar "env") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "a"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EApp (EVar "cevalArgs") (EVar "env")) (EVar "rest"))))))
(DTypeSig false "cBindName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "cBindName" ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "cInstallTopGroups" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "cInstallTopGroups" ((PVar "env") (PVar "cells") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "CBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "n"))) (EApp (EApp (EApp (EVar "cTopGroupValue") (EVar "env")) (EVar "n")) (EVar "clauses")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "binds0"))))
(DTypeSig false "cTopGroupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cTopGroupValue" ((PVar "env") (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body")))) (EVar "VUninit")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "cTopGroupValue" ((PVar "env") PWild (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EVar "map") (EApp (EVar "cClauseClosure") (EVar "env"))) (EVar "clauses"))))
(DTypeSig false "cValueBody" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "cValueBody" ((PCon "CBind" (PVar "n") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild PWild)) (EIf (EBinOp "&&" (EApp (EVar "isNullary") (EVar "pats")) (EBinOp "/=" (EVar "n") (ELit (LString "main")))) (EApp (EVar "Some") (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "cValueBody" (PWild) (EVar "None"))
(DTypeSig false "cInits" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "cInits" ((PVar "env") (PVar "cells") (PVar "binds")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "body")) (ETuple (EApp (EVar "cBindName") (EVar "b")) (ETuple (EApp (EApp (EVar "findCell") (EVar "cells")) (EApp (EVar "cBindName") (EVar "b"))) (ELam (PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body"))))))) (EApp (EVar "cValueBody") (EVar "b"))))) (EVar "binds")))
(DTypeSig false "cevalMain" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalMain" ((PVar "facts") (PVar "decls") (PVar "prog")) (EMatch (EApp (EApp (EVar "lookupBinding") (ELit (LString "main"))) (EApp (EApp (EApp (EVar "cevalProgram") (EVar "facts")) (EVar "decls")) (EVar "prog"))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "ppValue") (EApp (EVar "force") (EVar "v")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir eval: no `main` binding"))))))
(DTypeSig false "cevalOutput" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalOutput" ((PVar "facts") (PVar "decls") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EVar "cevalProgram") (EVar "facts")) (EVar "decls")) (EVar "prog"))) (DoLet false false PWild (EApp (EVar "cRunMainForEffect") (EVar "binds"))) (DoExpr (EApp (EVar "readOutput") (ELit LUnit)))))
(DTypeSig false "cRunMainForEffect" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cRunMainForEffect" ((PVar "binds")) (EMatch (EApp (EApp (EVar "lookupBinding") (ELit (LString "main"))) (EVar "binds")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "force") (EVar "v"))) (arm (PCon "None") () (EVar "VUnit"))))
(DTypeSig true "cevalMainOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalMainOf" ((PVar "facts") (PVar "decls") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "installMethodTables") (EVar "facts")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "cevalMain") (EVar "facts")) (EVar "decls")) (EVar "prog")))))
(DTypeSig true "cevalOutputOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalOutputOf" ((PVar "facts") (PVar "decls") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "installMethodTables") (EVar "facts")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "cevalOutput") (EVar "facts")) (EVar "decls")) (EVar "prog")))))
(DTypeSig false "installMethodTables" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "installMethodTables" ((PVar "facts") (PVar "decls")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "installDispatchTables") (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "decls"))) (DoExpr (ELit LUnit))))
(DData Private "CModInfo" ("v") ((variant "CModInfo" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "EvalEnv") (TyVar "v"))))) ())
(DTypeSig true "cevalModules" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "cevalModules" ((PVar "facts") (PVar "preludeDecls0") (PVar "modules0")) (EBlock (DoLet false false (PTuple (PVar "mangledPrelude") (PVar "mangledModules")) (EApp (EApp (EApp (EVar "mangleCtorCollisions") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "preludeDecls0")) (EVar "modules0"))) (DoLet false false (PVar "externs") (EApp (EVar "externBindings") (ELit LUnit))) (DoLet false false (PVar "shadowed") (EApp (EApp (EVar "catalogShadowedIn") (EBinOp "++" (EVar "mangledPrelude") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "mangledModules")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "externs")))) (DoLet false false (PVar "preludeDecls") (EApp (EApp (EVar "map") (EApp (EVar "mapDecl") (EApp (EVar "catalogRef") (EVar "shadowed")))) (EVar "mangledPrelude"))) (DoLet false false (PVar "modules") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "ds"))) (ETuple (EVar "m") (EApp (EApp (EVar "map") (EApp (EVar "mapDecl") (EApp (EVar "catalogRef") (EVar "shadowed")))) (EVar "ds"))))) (EVar "mangledModules"))) (DoLet false false (PVar "moduleDecls") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modules"))) (DoLet false false (PVar "allDecls") (EBinOp "++" (EVar "preludeDecls") (EVar "moduleDecls"))) (DoLet false false (PVar "dispositions") (EFieldAccess (EVar "facts") "pfDispositions")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctorToTypeRef")) (EApp (EVar "buildCtorToType") (EVar "allDecls")))) (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "allDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ffiExternNamesRef")) (EApp (EVar "externDeclNamesOfDecls") (EVar "allDecls")))) (DoLet false false (PVar "disp") (EApp (EApp (EVar "installDispatchTables") (EVar "dispositions")) (EVar "allDecls"))) (DoLet false false (PVar "ctors") (EApp (EVar "collectCtors") (EVar "allDecls"))) (DoLet false false (PVar "reqCounts") (EApp (EVar "instanceReqCounts") (EVar "allDecls"))) (DoLet false false (PVar "arities") (EApp (EVar "declaredMethodArities") (EVar "allDecls"))) (DoLet false false (PVar "preludeGroups") (EApp (EApp (EVar "lowerGroupsWith") (EVar "facts")) (EVar "preludeDecls"))) (DoLet false false (PVar "preludeImpls") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsWithFacts") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "dispositions")) (EVar "preludeDecls"))) (DoLet false false (PVar "shadowNames") (EApp (EVar "preludeShadowNames") (EVar "moduleDecls"))) (DoLet false false (PVar "preludeShared") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "cBindName") (EVar "b"))) (EVar "shadowNames"))))) (EVar "preludeGroups"))) (DoLet false false (PVar "preludePrivate") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "contains") (EApp (EVar "cBindName") (EVar "b"))) (EVar "shadowNames")))) (EVar "preludeGroups"))) (DoLet false false (PVar "globalNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "boolSeeds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "externs"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ctors"))) (EApp (EVar "implMethodNames") (EVar "allDecls"))) (EApp (EApp (EVar "map") (EVar "cBindName")) (EVar "preludeShared")))) (DoLet false false (PVar "globalCells") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EVar "globalNames"))) (DoLet false false (PVar "globalFrame") (EApp (EVar "indexedFrame") (EVar "globalCells"))) (DoLet false false (PVar "runtimeFrame") (EApp (EVar "indexedFrame") (EApp (EVar "runtimeCellsOf") (EBinOp "++" (EVar "externs") (EApp (EApp (EVar "externAliases") (ELam (PWild) (EVar "True"))) (EVar "externs")))))) (DoLet false false (PVar "privateCells") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "cBindName") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit")))))) (EVar "preludePrivate"))) (DoLet false false (PVar "globalEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EApp (EApp (EVar "globalFramesWith") (EVar "privateCells")) (EVar "globalFrame")) (EListLit (EVar "runtimeFrame"))))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cBuildModInfos") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "globalFrame")) (EVar "privateCells")) (EVar "runtimeFrame")) (EApp (EApp (EApp (EVar "coreImportExports") (EVar "privateCells")) (EVar "globalCells")) (EVar "preludeDecls"))) (EListLit)) (EListLit)) (EVar "modules"))) (DoLet false false (PVar "implEntries") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "cImplEntryValues") (EVar "globalEnv"))) (EVar "preludeImpls")) (EApp (EApp (EVar "flatMap") (EVar "cModImplValues")) (EVar "mods")))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "boolSeeds"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "externs"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EApp (EVar "coalesceImpls") (EVar "implEntries")))) (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared"))) (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate"))) (DoExpr (EApp (EVar "cInstallModGroups") (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "True")) (EVar "preludeModuleId")) (EBinOp "++" (EApp (EApp (EApp (EVar "cInits") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared")) (EApp (EApp (EApp (EVar "cInits") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CModInfo" (PVar "mid") PWild (PVar "cbinds") PWild (PVar "cells") (PVar "menv"))) (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "False")) (EVar "mid")) (EApp (EApp (EApp (EVar "cInits") (EVar "menv")) (EVar "cells")) (EVar "cbinds"))))) (EVar "mods"))) (DoExpr (EApp (EVar "cRootLocals") (EVar "mods")))))
(DTypeSig false "catalogShadowedIn" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "catalogShadowedIn" ((PVar "decls") (PVar "externNames")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "implMethodNames") (EVar "decls")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "collectCtors") (EVar "decls"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "held")))) (EVar "externNames"))) (EVar "omEmpty")))))
(DTypeSig false "catalogRef" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "catalogRef" ((PVar "shadowed") (PCon "ERef" (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "n")))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (ELit (LString "runtime"))) (EBinOp "||" (EBinOp "/=" (EVar "x") (EVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "shadowed")))) (EApp (EApp (EVar "ERef") (EApp (EVar "runtimeExternSymbol") (EVar "n"))) (EApp (EVar "Global") (EVar "i"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "catalogRef" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "externAliases" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "externAliases" ((PVar "named") (PVar "externs")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "v"))) (ETuple (EApp (EVar "runtimeExternSymbol") (EVar "n")) (EVar "v")))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "named") (EVar "n")))) (EVar "externs"))))
(DTypeSig false "cBuildModInfos" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e"))))))))))))))))
(DFunDef false "cBuildModInfos" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "globalFrame") (PVar "privateCells") (PVar "runtimeFrame") (PVar "coreSurface") (PVar "fulls") (PVar "exportsMap") (PVar "mods")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "fullsSoFar")) (ELam ((PVar "exportsSoFar")) (ELam ((PVar "pending")) (EMatch (EVar "pending") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) () (EBlock (DoLet false false (PVar "cbinds") (EApp (EApp (EVar "lowerGroupsWith") (EVar "facts")) (EVar "decls"))) (DoLet false false (PVar "cimpls") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsWithFacts") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "decls"))) (DoLet false false (PVar "modCtors") (EApp (EVar "collectCtors") (EVar "decls"))) (DoLet false false (PVar "localCells") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "cBindName")) (EVar "cbinds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modCtors")))) (EApp (EApp (EVar "foreignCells") (EVar "mid")) (EVar "decls")))) (DoLet false false (PVar "coreExports") (EApp (EApp (EApp (EVar "moduleCoreExports") (EVar "coreSurface")) (EVar "localCells")) (EVar "decls"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "importFrameOf") (EVar "coreExports")) (EApp (EApp (EApp (EApp (EVar "importsMapFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "mid")) (EVar "fullsSoFar")) (EVar "exportsSoFar"))) (EVar "decls"))) (DoLet false false (PVar "menv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "indexedFrame") (EVar "localCells")) (EApp (EVar "indexedFrame") (EVar "imports"))) (EApp (EApp (EApp (EVar "moduleGlobalFrames") (EVar "privateCells")) (EVar "globalFrame")) (EVar "decls"))) (EListLit (EVar "runtimeFrame"))))) (DoLet false false (PVar "exportsUnder") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleExports") (EVar "v")) (EVar "coreExports")) (EVar "exportsSoFar")) (EVar "globalFrame")) (EVar "localCells")) (EVar "decls")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CModInfo") (EVar "mid")) (EVar "decls")) (EVar "cbinds")) (EVar "cimpls")) (EVar "localCells")) (EVar "menv")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "withSubjectFull") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "mid")) (EApp (EVar "exportsUnder") (EVar "FullView"))) (EVar "fullsSoFar"))) (EBinOp "::" (ETuple (EVar "mid") (EApp (EVar "exportsUnder") (EVar "ExportedView"))) (EVar "exportsSoFar"))) (EVar "rest"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fulls")) (EVar "exportsMap")) (EVar "mods")))))
(DTypeSig false "cModImplValues" (TyFun (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cModImplValues" ((PCon "CModInfo" PWild PWild PWild (PVar "cimpls") PWild (PVar "menv"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "cImplEntryValues") (EVar "menv"))) (EVar "cimpls")))
(DTypeSig false "cInstallModGroups" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "cInstallModGroups" ((PList)) (ELit LUnit))
(DFunDef false "cInstallModGroups" ((PCons (PCon "CModInfo" PWild (PVar "decls") (PVar "cbinds") PWild (PVar "cells") (PVar "menv")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "menv")) (EVar "cells")) (EVar "cbinds"))) (DoLet false false PWild (EMatch (EVar "menv") (arm (PCon "EvalEnv" PWild (PCons (PVar "localFrame") PWild)) () (EApp (EApp (EVar "installFrameConsts") (EVar "localFrame")) (EApp (EVar "collectCtors") (EVar "decls")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "module environment has no local frame")))))) (DoExpr (EApp (EVar "cInstallModGroups") (EVar "rest")))))
(DTypeSig false "cRootLocals" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cRootLocals" ((PList)) (EListLit))
(DFunDef false "cRootLocals" ((PList (PCon "CModInfo" PWild PWild PWild PWild (PVar "cells") PWild))) (EApp (EApp (EVar "map") (EVar "cellResult")) (EVar "cells")))
(DFunDef false "cRootLocals" ((PCons PWild (PVar "rest"))) (EApp (EVar "cRootLocals") (EVar "rest")))
(DTypeSig true "cevalModulesOutput" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String"))))
(DFunDef false "cevalModulesOutput" ((PVar "preludeDecls") (PVar "modules")) (EApp (EApp (EApp (EVar "cevalModulesOutputFacts") (EVar "emptyFacts")) (EVar "preludeDecls")) (EVar "modules")))
(DTypeSig true "cevalModulesOutputFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))))
(DFunDef false "cevalModulesOutputFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EVar "cevalModules") (EVar "facts")) (EVar "preludeDecls")) (EVar "modules"))) (DoLet false false PWild (EApp (EVar "cRunMainForEffect") (EVar "binds"))) (DoExpr (EApp (EVar "readOutput") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "TyConOrigin" true) (mem "Lit" true) (mem "Pat" true) (mem "Addr" true) (mem "Decl" false) (mem "Expr" true) (mem "NameRef" true) (mem "Ident" true) (mem "Ns" true) (mem "Loc" true) (mem "noBinderId" false) (mem "identModule" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapDecl" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CProgram" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerGroupsWith" false) (mem "lowerImplsWithFacts" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "instanceReqCounts" false) (mem "declaredMethodArities" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "cellExterns" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "emptyFacts" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "contains" false) (mem "filterList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisions" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" false) (mem "buildCtorToType" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" false) (mem "force" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "makeCtor" false) (mem "boolSeeds" false) (mem "ctorToTypeRef" false) (mem "collectCtors" false) (mem "installCtorFieldOrders" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "env") ((mem "indexedFrame" false) (mem "lookupEnv" false) (mem "extendEnv" false) (mem "pushFrame" false) (mem "findCell" false) (mem "startsWithAt" false) (mem "installFrameConsts" false) (mem "cellResult" false) (mem "lookupBinding" false) (mem "runtimeCellsOf" false) (mem "ffiExternNamesRef" false) (mem "externDeclNamesOfDecls" false))))
(DUse false (UseGroup ("eval" "patterns") ((mem "matchPat" false))))
(DUse false (UseGroup ("eval" "records") ((mem "evalRecordUpdate" false) (mem "recordCreateValue" false) (mem "evalValueField" false) (mem "evalField" false) (mem "evalVariantUpdate" false) (mem "variantUpdateMiss" false))))
(DUse false (UseGroup ("eval" "operators") ((mem "evalArithAt" false) (mem "evalUnopAt" false) (mem "consVal" false) (mem "appendVal" false) (mem "evalRange" false) (mem "rangeListMk" false) (mem "rangeArrayMk" false))))
(DUse false (UseGroup ("eval" "clauses") ((mem "isNullary" false))))
(DUse false (UseGroup ("eval" "dispatch") ((mem "narrowToIface" false))))
(DUse false (UseGroup ("eval" "dict_params") ((mem "installDispatchTables" false))))
(DUse false (UseGroup ("eval" "dicts") ((mem "methodAtNarrow" false) (mem "requireMethodRoute" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "applyDicts" false) (mem "applyMethodDicts" false) (mem "applyValues" false))))
(DUse false (UseGroup ("eval" "impls") ((mem "coalesceImpls" false) (mem "implMethodNames" false))))
(DUse false (UseGroup ("eval" "top_groups") ((mem "oneModuleFacts" false) (mem "initScope" false))))
(DUse false (UseGroup ("eval" "module_frames") ((mem "moduleExports" false) (mem "importsMapFor" false) (mem "withSubjectFull" false) (mem "importFrameOf" false) (mem "ModExports" true) (mem "preludeShadowNames" false) (mem "globalFramesWith" false) (mem "moduleGlobalFrames" false) (mem "coreImportExports" false) (mem "moduleCoreExports" false) (mem "CoreSurface" true) (mem "foreignCells" false))))
(DUse false (UseGroup ("eval" "output") ((mem "readOutput" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "externBindings" false))))
(DTypeSig true "ceval" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "ceval" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litValue") (EVar "l")))
(DFunDef false "ceval" ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CApp" (PAs "f" (POr (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (PVar "args") PWild)) (EBlock (DoLet false false (PVar "vs") (EApp (EApp (EVar "cevalArgs") (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "applyValues") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "f"))) (EVar "vs")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBlock (DoLet false false (PVar "fv") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "applyValues") (EVar "fv")) (EApp (EApp (EVar "cevalArgs") (EVar "env")) (EVar "args"))))))
(DFunDef false "ceval" ((PVar "env") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CLet" (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "cevalRecLet") (EVar "env")) (EVar "f")) (EVar "e1")) (EVar "e2")))
(DFunDef false "ceval" ((PVar "env") (PCon "CLet" PWild (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "cevalLet") (EVar "env")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "ceval" ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "cevalLetGroup") (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "ceval" ((PVar "env") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "cevalMatch") (EVar "env")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "ceval" ((PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EApp (EVar "cevalDecision") (EVar "env")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "scrut"))) (EVar "arms")) (EVar "tree")))
(DFunDef false "ceval" ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "cevalIf") (EVar "env")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "c"))) (EVar "t")) (EVar "e")))
(DFunDef false "ceval" ((PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EApp (EApp (EApp (EApp (EVar "cevalBinPrim") (EVar "op")) (EVar "tag")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "r"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CUnOp" (PVar "op") (PVar "e") PWild (PVar "loc"))) (EApp (EApp (EApp (EVar "evalUnopAt") (EVar "loc")) (EVar "op")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CTuple" (PVar "es"))) (EApp (EVar "VTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "ceval") (EVar "env"))) (EVar "es"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CList" (PVar "es"))) (EApp (EVar "VList") (EApp (EApp (EMethodRef "map") (EApp (EVar "ceval") (EVar "env"))) (EVar "es"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "cevalBlock") (EVar "env")) (EVar "stmts")))
(DFunDef false "ceval" ((PVar "env") (PCon "CArray" (PVar "es"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EVar "ceval") (EVar "env"))) (EVar "es")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "recordCreateValue") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "cevalField") (EVar "env"))) (EVar "fields"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EVar "evalRecordUpdate") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cevalField") (EVar "env"))) (EVar "fields"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "evalVariantUpdate") (EVar "con")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cevalField") (EVar "env"))) (EVar "fields"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CFieldAccess" (PVar "e") (PLit (LString "value")) PWild PWild)) (EApp (EVar "evalValueField") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))))
(DFunDef false "ceval" ((PVar "env") (PCon "CFieldAccess" (PVar "e") (PVar "field") PWild PWild)) (EApp (EApp (EVar "evalField") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (EVar "field")))
(DFunDef false "ceval" ((PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeListMk")))
(DFunDef false "ceval" ((PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeArrayMk")))
(DFunDef false "ceval" ((PVar "env") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") PWild (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EBlock (DoLet false false (PVar "routed") (EApp (EApp (EApp (EVar "requireMethodRoute") (EVar "name")) (EVar "iface")) (EVar "route"))) (DoLet false false (PTuple (PVar "narrowed") (PVar "fwdReqs")) (EApp (EApp (EApp (EVar "methodAtNarrow") (EVar "env")) (EApp (EApp (EVar "narrowToIface") (EVar "iface")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name")))) (EVar "routed"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyMethodDicts") (EVar "env")) (EVar "name")) (EVar "routed")) (EVar "narrowed")) (EVar "fwdReqs")) (EVar "implRoutes")) (EVar "methRoutes")))))
(DFunDef false "ceval" ((PVar "env") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name"))) (EVar "routes")))
(DFunDef false "ceval" ((PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DTypeSig false "cevalField" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CField") (TyEffect () (Some "e") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalField" ((PVar "env") (PCon "CField" (PVar "k") PWild (PVar "e"))) (ETuple (EVar "k") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))))
(DTypeSig false "litValue" (TyFun (TyCon "Lit") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "litValue" ((PCon "LInt" (PVar "n"))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "litValue" ((PCon "LByte" (PVar "n"))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "litValue" ((PCon "LFloat" (PVar "f"))) (EApp (EVar "VFloat") (EVar "f")))
(DFunDef false "litValue" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "litValue" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
(DFunDef false "litValue" ((PCon "LString" (PVar "s"))) (EApp (EVar "VString") (EVar "s")))
(DFunDef false "litValue" ((PCon "LChar" (PVar "c"))) (EApp (EVar "VChar") (EVar "c")))
(DFunDef false "litValue" ((PCon "LBool" (PVar "b"))) (EApp (EVar "VBool") (EVar "b")))
(DFunDef false "litValue" ((PCon "LUnit")) (EVar "VUnit"))
(DTypeSig false "cevalBinPrim" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalBinPrim" ((PLit (LString "::")) PWild (PVar "l") (PVar "r")) (EApp (EApp (EVar "consVal") (EVar "l")) (EVar "r")))
(DFunDef false "cevalBinPrim" ((PLit (LString "++")) PWild (PVar "l") (PVar "r")) (EApp (EApp (EVar "appendVal") (EVar "l")) (EVar "r")))
(DFunDef false "cevalBinPrim" ((PVar "op") (PVar "tag") (PVar "l") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "evalArithAt") (EVar "tag")) (EVar "op")) (EVar "l")) (EVar "r")))
(DTypeSig false "cevalIf" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VBool" (PCon "True")) (PVar "t") PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "t")))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VCon" (PLit (LString "True")) (PList)) (PVar "t") PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "t")))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VBool" (PCon "False")) PWild (PVar "e")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DFunDef false "cevalIf" ((PVar "env") (PCon "VCon" (PLit (LString "False")) (PList)) PWild (PVar "e")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DFunDef false "cevalIf" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "if condition is not a Bool"))))
(DTypeSig false "cevalMatch" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalMatch" ((PVar "env") (PVar "sv") (PVar "arms")) (EApp (EApp (EApp (EApp (EVar "cevalMatchFrom") (EVar "env")) (EVar "sv")) (EVar "arms")) (EVar "arms")))
(DTypeSig false "cevalMatchFrom" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalMatchFrom" ((PVar "env") (PVar "sv") (PVar "arms") (PVar "rest0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "panic") (ELit (LString "no matching clause in match")))) (clause ((PCons (PVar "arm") (PVar "rest"))) (EMatch (EApp (EApp (EVar "cArmParts") (EVar "arms")) (EVar "arm")) (arm (PCon "Some" (PCon "ArmParts" (PVar "pat") (PVar "guards") (PVar "body"))) () (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "sv")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "cevalGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "ceval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir match: or-pattern candidate names no arm")))))))) (EApp (EVar "go") (EVar "rest0"))))
(DData Private "ArmParts" () ((variant "ArmParts" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr")))) ())
(DTypeSig false "cArmParts" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "ArmParts")))))
(DFunDef false "cArmParts" (PWild (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "ArmParts") (EVar "pat")) (EVar "guards")) (EVar "body"))))
(DFunDef false "cArmParts" ((PVar "arms") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "owner")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "ArmParts") (EVar "pat")) (EVar "guards")) (EVar "body")))) (arm PWild () (EVar "None"))))
(DTypeSig false "cevalGuards" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalGuards" ((PVar "env") (PList)) (EApp (EVar "Some") (EVar "env")))
(DFunDef false "cevalGuards" ((PVar "env") (PCons (PCon "CGBool" (PVar "g")) (PVar "qs"))) (EMatch (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "g")) (arm (PCon "VBool" (PCon "True")) () (EApp (EApp (EVar "cevalGuards") (EVar "env")) (EVar "qs"))) (arm (PCon "VCon" (PLit (LString "True")) (PList)) () (EApp (EApp (EVar "cevalGuards") (EVar "env")) (EVar "qs"))) (arm PWild () (EVar "None"))))
(DFunDef false "cevalGuards" ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "qs"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "p")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "cevalGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "b"))) (EVar "qs"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "cevalDecision" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalDecision" ((PVar "env") (PVar "root") (PVar "arms") (PVar "tree")) (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EListLit (EVar "root"))) (EVar "tree")))
(DTypeSig false "cevalTree" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "cevalTree" ((PVar "env") (PVar "root") (PVar "arms") (PVar "occs0") (PVar "tree0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CTFail" (PCon "LetRefuted" PWild))) (EApp (EVar "panic") (ELit (LString "let pattern match failure")))) (clause (PWild (PCon "CTFail" (PCon "NoArm" PWild))) (EApp (EVar "panic") (ELit (LString "no matching clause in match")))) (clause (PWild (PCon "CTFail" (PCon "VariantMiss" (PVar "site") (PVar "con")))) (EApp (EApp (EVar "variantUpdateMiss") (EVar "site")) (EVar "con"))) (clause (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EApp (EVar "cevalArm") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "i"))) (clause ((PVar "occs") (PCon "CTGuard" (PVar "i") (PVar "fail"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalGuardedArm") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "i")) (EVar "fail"))) (clause ((PVar "occs") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "go") (EApp (EVar "cOccsTail") (EVar "occs"))) (EMethodRef "sub"))) (clause ((PVar "occs") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalSwitch") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "branches")) (EVar "dft"))))) (EApp (EApp (EVar "go") (EVar "occs0")) (EVar "tree0"))))
(DTypeSig false "cOccsTail" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cOccsTail" ((PList)) (EListLit))
(DFunDef false "cOccsTail" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "cevalArm" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalArm" ((PVar "env") (PVar "root") (PVar "arms") (PVar "i")) (EMatch (EApp (EApp (EVar "nthArmParts") (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PCon "ArmParts" (PVar "pat") PWild (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "cevalArmBody") (EVar "env")) (EVar "root")) (EVar "pat")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir decision tree: arm index out of range"))))))
(DTypeSig false "nthArmParts" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ArmParts")))))
(DFunDef false "nthArmParts" ((PVar "arms") (PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "i"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "cArmParts") (EVar "arms")) (EVar "arm")))))
(DTypeSig false "cevalArmBody" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalArmBody" ((PVar "env") (PVar "root") (PVar "pat") (PVar "body")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "root")) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "ceval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir decision tree: leaf pattern did not match scrutinee"))))))
(DTypeSig false "cevalGuardedArm" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "cevalGuardedArm" ((PVar "env") (PVar "root") (PVar "arms") (PVar "occs") (PVar "i") (PVar "fail")) (EMatch (EApp (EApp (EVar "nthArmParts") (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PCon "ArmParts" (PVar "pat") (PVar "guards") (PVar "body"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalGuardedBody") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "pat")) (EVar "guards")) (EVar "body")) (EVar "fail"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir decision tree: guarded arm index out of range"))))))
(DTypeSig false "cevalGuardedBody" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "cevalGuardedBody" ((PVar "env") (PVar "root") (PVar "arms") (PVar "occs") (PVar "pat") (PVar "guards") (PVar "body") (PVar "fail")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "root")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "fail"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "cevalGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "ceval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "occs")) (EVar "fail")))))))
(DTypeSig false "cevalSwitch" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "cevalSwitch" ((PVar "env") (PVar "root") (PVar "arms") (PList) (PVar "_branches") (PVar "dft")) (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EListLit)) (EVar "dft")))
(DFunDef false "cevalSwitch" ((PVar "env") (PVar "root") (PVar "arms") (PCons (PVar "v") (PVar "rest")) (PVar "branches") (PVar "dft")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cevalSwitchOn") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "v")) (EVar "rest")) (EVar "branches")) (EVar "dft")))
(DTypeSig false "cevalSwitchOn" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "cevalSwitchOn" ((PVar "env") (PVar "root") (PVar "arms") (PVar "v") (PVar "rest") (PVar "branches0") (PVar "dft")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EVar "rest")) (EVar "dft"))) (clause ((PCons (PCon "CTBranch" (PVar "head") (PVar "sub")) (PVar "more"))) (EMatch (EApp (EApp (EVar "headExtract") (EVar "head")) (EVar "v")) (arm (PCon "Some" (PVar "subs")) () (EApp (EApp (EApp (EApp (EApp (EVar "cevalTree") (EVar "env")) (EVar "root")) (EVar "arms")) (EBinOp "++" (EVar "subs") (EVar "rest"))) (EMethodRef "sub"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "more"))))))) (EApp (EVar "go") (EVar "branches0"))))
(DTypeSig false "headExtract" (TyFun (TyCon "CHead") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "headExtract" ((PCon "HCon" (PVar "c") (PVar "a")) (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EVar "cBinders") (EVar "a")))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HTuple" (PVar "n")) (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PTuple") (EApp (EVar "cBinders") (EVar "n")))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HCons") (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EApp (EVar "PCons") (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$d0"))) (EVar "unplaced")) (EVar "noBinderId"))) (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$d1"))) (EVar "unplaced")) (EVar "noBinderId")))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HNil") (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PList") (EListLit))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HUnit") (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PLit") (EVar "LUnit"))) (EVar "v")))
(DFunDef false "headExtract" ((PCon "HLit" (PVar "l")) (PVar "v")) (EApp (EApp (EVar "extractWith") (EApp (EVar "PLit") (EVar "l"))) (EVar "v")))
(DTypeSig false "extractWith" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "extractWith" ((PVar "p") (PVar "v")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "snd"))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v"))))
(DTypeSig false "cBinders" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "cBinders" ((PVar "n")) (EApp (EApp (EVar "cBindersGo") (ELit (LInt 0))) (EVar "n")))
(DTypeSig false "cBindersGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "cBindersGo" ((PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (ELit (LString "$d")) (EApp (EVar "intToString") (EVar "i")))) (EVar "unplaced")) (EVar "noBinderId")) (EApp (EApp (EVar "cBindersGo") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nthArm" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CArm")))))
(DFunDef false "nthArm" ((PCons (PVar "a") PWild) (PLit (LInt 0))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "nthArm" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "nthArm") (EVar "rest")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))
(DFunDef false "nthArm" ((PList) PWild) (EVar "None"))
(DTypeSig false "cevalRecLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalRecLet" ((PVar "env") (PVar "f") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "VUnit"))) (DoLet false false (PVar "recEnv") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "f") (EVar "cell"))))) (DoLet false false (PVar "v") (EApp (EApp (EVar "ceval") (EVar "recEnv")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "ceval") (EVar "recEnv")) (EVar "e2")))))
(DTypeSig false "cevalLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cevalLet" ((PVar "env") (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e1"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "let pattern match failure")))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "ceval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "e2")))))
(DTypeSig false "cevalBlock" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cevalBlock" (PWild (PList)) (EVar "VUnit"))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSLet" (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e")))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "cBlockRecEnv") (EVar "env")) (EVar "f")) (EVar "e"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSLet" PWild (PVar "pat") (PVar "e")))) (EApp (EApp (EApp (EVar "cBlockLetLast") (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "cevalBlock") (EVar "env")) (EVar "rest")))))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSLet" (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "cevalBlock") (EApp (EApp (EApp (EVar "cBlockRecEnv") (EVar "env")) (EVar "f")) (EVar "e"))) (EVar "rest")))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "cBlockLet") (EVar "env")) (EVar "pat")) (EVar "e")) (EVar "rest")))
(DFunDef false "cevalBlock" ((PVar "env") (PList (PCon "CSAssign" PWild (PVar "e")))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "cevalBlock" ((PVar "env") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "cevalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EListLit (ETuple (EVar "x") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e")))))) (EVar "rest")))
(DTypeSig false "cBlockRecEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cBlockRecEnv" ((PVar "env") (PVar "f") (PVar "e")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "VUnit"))) (DoLet false false (PVar "recEnv") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "f") (EVar "cell"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ceval") (EVar "recEnv")) (EVar "e")))) (DoExpr (EVar "recEnv"))))
(DTypeSig false "cBlockLetLast" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cBlockLetLast" ((PVar "env") (PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "let pattern match failure in block")))) (arm (PCon "Some" PWild) () (EVar "VUnit"))))
(DTypeSig false "cBlockLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cBlockLet" ((PVar "env") (PVar "pat") (PVar "e") (PVar "rest")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "let pattern match failure in block")))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "cevalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "rest")))))
(DTypeSig false "cevalLetGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalLetGroup" ((PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "map") (EVar "cBindCell")) (EVar "binds"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "cInstallGroup") (EVar "env2")) (EVar "cells")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "ceval") (EVar "env2")) (EVar "body")))))
(DTypeSig false "cBindCell" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cBindCell" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "VUnit"))))
(DTypeSig false "cInstallGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "cInstallGroup" ((PVar "env") (PVar "cells") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "name"))) (EApp (EApp (EVar "cGroupValue") (EVar "env")) (EVar "clauses")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "binds0"))))
(DTypeSig false "cGroupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cGroupValue" ((PVar "env") (PList (PCon "CClause" (PVar "pats") (PVar "body")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body")) (EIf (EVar "otherwise") (EApp (EApp (EVar "cClauseClosure") (EVar "env")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "cGroupValue" ((PVar "env") (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EMethodRef "map") (EApp (EVar "cClauseClosure") (EVar "env"))) (EVar "clauses"))))
(DTypeSig false "cClauseClosure" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CClause") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cClauseClosure" ((PVar "env") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))))
(DTypeSig false "cevalProgram" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "cevalProgram" ((PVar "facts") (PVar "decls") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorToType") (PVar "implEntries") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctorToTypeRef")) (EVar "ctorToType"))) (DoLet false false (PVar "ctors") (EApp (EApp (EMethodRef "map") (EVar "ctorBinding")) (EVar "ctorArs"))) (DoLet false false (PVar "externs") (EApp (EVar "externBindings") (ELit LUnit))) (DoLet false false (PVar "bound") (EBinOp "++" (EVar "externs") (EApp (EApp (EVar "externAliases") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "cellExterns")))) (EVar "externs")))) (DoLet false false (PVar "allNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "boolSeeds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bound"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ctors"))) (EApp (EApp (EMethodRef "map") (EVar "cBindName")) (EVar "groups"))) (EApp (EVar "cImplMethodNames") (EVar "implEntries")))) (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EVar "allNames"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "importFrameOf") (EApp (EApp (EApp (EVar "moduleCoreExports") (EApp (EVar "CoreWithin") (EApp (EApp (EVar "ModExports") (EListLit)) (EListLit)))) (EVar "cells")) (EVar "decls"))) (EListLit)) (EVar "decls"))) (DoLet false false (PVar "frame") (EApp (EVar "indexedFrame") (EBinOp "++" (EVar "cells") (EVar "imports")))) (DoLet false false (PVar "env") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EVar "frame")))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EVar "boolSeeds"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "frame")) (EApp (EVar "coalesceImpls") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "cImplEntryValues") (EVar "env"))) (EVar "implEntries"))))) (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "env")) (EVar "cells")) (EVar "groups"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "initScope") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EListLit)) (ELit (LString "")))) (EVar "False")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "cInits") (EVar "env")) (EVar "cells")) (EVar "groups")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "cellResult")) (EVar "cells")))))
(DTypeSig false "ctorBinding" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "ctorBinding" ((PTuple (PVar "name") (PVar "arity"))) (ETuple (EVar "name") (EApp (EApp (EVar "makeCtor") (EVar "name")) (EVar "arity"))))
(DTypeSig false "cImplMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cImplMethodNames" ((PVar "entries")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "cImplEntryNames")) (EVar "entries"))))
(DTypeSig false "cImplEntryNames" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cImplEntryNames" ((PCon "CImplEntry" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DTypeSig false "cImplEntryValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cImplEntryValue" ((PVar "env") (PCon "CImplEntry" (PVar "name") (PVar "score") PWild (PVar "body"))) (ETuple (EVar "name") (ETuple (EVar "score") (EApp (EApp (EVar "cImplBodyValue") (EVar "env")) (EVar "body")))))
(DTypeSig false "cImplEntryValues" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cImplEntryValues" ((PVar "env") (PVar "ent")) (EListLit (EApp (EApp (EVar "cImplEntryValue") (EVar "env")) (EVar "ent"))))
(DTypeSig false "cImplBodyValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "CImplBody") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cImplBodyValue" ((PVar "env") (PCon "CImplTagged" (PVar "tag") (PVar "key") PWild PWild (PVar "positions") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "key")) (EVar "positions")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "cImplMethodValue") (EVar "env")) (EVar "pats")) (EVar "body"))))
(DFunDef false "cImplBodyValue" ((PVar "env") (PCon "CImplDefault" PWild (PVar "tag") (PVar "key") PWild (PVar "positions") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "key")) (EVar "positions")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "cImplMethodValue") (EVar "env")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "cImplMethodValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cImplMethodValue" ((PVar "env") (PList) (PVar "body")) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body")))))
(DFunDef false "cImplMethodValue" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))))
(DTypeSig false "cevalArgs" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cevalArgs" (PWild (PList)) (EListLit))
(DFunDef false "cevalArgs" ((PVar "env") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "a"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EApp (EVar "cevalArgs") (EVar "env")) (EVar "rest"))))))
(DTypeSig false "cBindName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "cBindName" ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "cInstallTopGroups" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "cInstallTopGroups" ((PVar "env") (PVar "cells") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "CBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "n"))) (EApp (EApp (EApp (EVar "cTopGroupValue") (EVar "env")) (EVar "n")) (EVar "clauses")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "binds0"))))
(DTypeSig false "cTopGroupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cTopGroupValue" ((PVar "env") (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body")))) (EVar "VUninit")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EVar "pats")) (ELam ((PVar "e")) (EApp (EApp (EVar "ceval") (EVar "e")) (EVar "body")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "cTopGroupValue" ((PVar "env") PWild (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EMethodRef "map") (EApp (EVar "cClauseClosure") (EVar "env"))) (EVar "clauses"))))
(DTypeSig false "cValueBody" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "cValueBody" ((PCon "CBind" (PVar "n") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild PWild)) (EIf (EBinOp "&&" (EApp (EVar "isNullary") (EVar "pats")) (EBinOp "/=" (EVar "n") (ELit (LString "main")))) (EApp (EVar "Some") (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "cValueBody" (PWild) (EVar "None"))
(DTypeSig false "cInits" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "cInits" ((PVar "env") (PVar "cells") (PVar "binds")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "body")) (ETuple (EApp (EVar "cBindName") (EVar "b")) (ETuple (EApp (EApp (EVar "findCell") (EVar "cells")) (EApp (EVar "cBindName") (EVar "b"))) (ELam (PWild) (EApp (EApp (EVar "ceval") (EVar "env")) (EVar "body"))))))) (EApp (EVar "cValueBody") (EVar "b"))))) (EVar "binds")))
(DTypeSig false "cevalMain" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalMain" ((PVar "facts") (PVar "decls") (PVar "prog")) (EMatch (EApp (EApp (EVar "lookupBinding") (ELit (LString "main"))) (EApp (EApp (EApp (EVar "cevalProgram") (EVar "facts")) (EVar "decls")) (EVar "prog"))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "ppValue") (EApp (EVar "force") (EVar "v")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir eval: no `main` binding"))))))
(DTypeSig false "cevalOutput" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalOutput" ((PVar "facts") (PVar "decls") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EVar "cevalProgram") (EVar "facts")) (EVar "decls")) (EVar "prog"))) (DoLet false false PWild (EApp (EVar "cRunMainForEffect") (EVar "binds"))) (DoExpr (EApp (EVar "readOutput") (ELit LUnit)))))
(DTypeSig false "cRunMainForEffect" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cRunMainForEffect" ((PVar "binds")) (EMatch (EApp (EApp (EVar "lookupBinding") (ELit (LString "main"))) (EVar "binds")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "force") (EVar "v"))) (arm (PCon "None") () (EVar "VUnit"))))
(DTypeSig true "cevalMainOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalMainOf" ((PVar "facts") (PVar "decls") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "installMethodTables") (EVar "facts")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "cevalMain") (EVar "facts")) (EVar "decls")) (EVar "prog")))))
(DTypeSig true "cevalOutputOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "String")))))
(DFunDef false "cevalOutputOf" ((PVar "facts") (PVar "decls") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "installMethodTables") (EVar "facts")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "cevalOutput") (EVar "facts")) (EVar "decls")) (EVar "prog")))))
(DTypeSig false "installMethodTables" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "installMethodTables" ((PVar "facts") (PVar "decls")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "installDispatchTables") (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "decls"))) (DoExpr (ELit LUnit))))
(DData Private "CModInfo" ("v") ((variant "CModInfo" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "EvalEnv") (TyVar "v"))))) ())
(DTypeSig true "cevalModules" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "cevalModules" ((PVar "facts") (PVar "preludeDecls0") (PVar "modules0")) (EBlock (DoLet false false (PTuple (PVar "mangledPrelude") (PVar "mangledModules")) (EApp (EApp (EApp (EVar "mangleCtorCollisions") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "preludeDecls0")) (EVar "modules0"))) (DoLet false false (PVar "externs") (EApp (EVar "externBindings") (ELit LUnit))) (DoLet false false (PVar "shadowed") (EApp (EApp (EVar "catalogShadowedIn") (EBinOp "++" (EVar "mangledPrelude") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "mangledModules")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "externs")))) (DoLet false false (PVar "preludeDecls") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapDecl") (EApp (EVar "catalogRef") (EVar "shadowed")))) (EVar "mangledPrelude"))) (DoLet false false (PVar "modules") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "ds"))) (ETuple (EVar "m") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapDecl") (EApp (EVar "catalogRef") (EVar "shadowed")))) (EVar "ds"))))) (EVar "mangledModules"))) (DoLet false false (PVar "moduleDecls") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modules"))) (DoLet false false (PVar "allDecls") (EBinOp "++" (EVar "preludeDecls") (EVar "moduleDecls"))) (DoLet false false (PVar "dispositions") (EFieldAccess (EVar "facts") "pfDispositions")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctorToTypeRef")) (EApp (EVar "buildCtorToType") (EVar "allDecls")))) (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "allDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ffiExternNamesRef")) (EApp (EVar "externDeclNamesOfDecls") (EVar "allDecls")))) (DoLet false false (PVar "disp") (EApp (EApp (EVar "installDispatchTables") (EVar "dispositions")) (EVar "allDecls"))) (DoLet false false (PVar "ctors") (EApp (EVar "collectCtors") (EVar "allDecls"))) (DoLet false false (PVar "reqCounts") (EApp (EVar "instanceReqCounts") (EVar "allDecls"))) (DoLet false false (PVar "arities") (EApp (EVar "declaredMethodArities") (EVar "allDecls"))) (DoLet false false (PVar "preludeGroups") (EApp (EApp (EVar "lowerGroupsWith") (EVar "facts")) (EVar "preludeDecls"))) (DoLet false false (PVar "preludeImpls") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsWithFacts") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "dispositions")) (EVar "preludeDecls"))) (DoLet false false (PVar "shadowNames") (EApp (EVar "preludeShadowNames") (EVar "moduleDecls"))) (DoLet false false (PVar "preludeShared") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "cBindName") (EVar "b"))) (EVar "shadowNames"))))) (EVar "preludeGroups"))) (DoLet false false (PVar "preludePrivate") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "contains") (EApp (EVar "cBindName") (EVar "b"))) (EVar "shadowNames")))) (EVar "preludeGroups"))) (DoLet false false (PVar "globalNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "boolSeeds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "externs"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ctors"))) (EApp (EVar "implMethodNames") (EVar "allDecls"))) (EApp (EApp (EMethodRef "map") (EVar "cBindName")) (EVar "preludeShared")))) (DoLet false false (PVar "globalCells") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EVar "globalNames"))) (DoLet false false (PVar "globalFrame") (EApp (EVar "indexedFrame") (EVar "globalCells"))) (DoLet false false (PVar "runtimeFrame") (EApp (EVar "indexedFrame") (EApp (EVar "runtimeCellsOf") (EBinOp "++" (EVar "externs") (EApp (EApp (EVar "externAliases") (ELam (PWild) (EVar "True"))) (EVar "externs")))))) (DoLet false false (PVar "privateCells") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "cBindName") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit")))))) (EVar "preludePrivate"))) (DoLet false false (PVar "globalEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EApp (EApp (EVar "globalFramesWith") (EVar "privateCells")) (EVar "globalFrame")) (EListLit (EVar "runtimeFrame"))))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cBuildModInfos") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "globalFrame")) (EVar "privateCells")) (EVar "runtimeFrame")) (EApp (EApp (EApp (EVar "coreImportExports") (EVar "privateCells")) (EVar "globalCells")) (EVar "preludeDecls"))) (EListLit)) (EListLit)) (EVar "modules"))) (DoLet false false (PVar "implEntries") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "cImplEntryValues") (EVar "globalEnv"))) (EVar "preludeImpls")) (EApp (EApp (EDictApp "flatMap") (EVar "cModImplValues")) (EVar "mods")))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "boolSeeds"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "externs"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EApp (EVar "coalesceImpls") (EVar "implEntries")))) (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared"))) (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate"))) (DoExpr (EApp (EVar "cInstallModGroups") (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "True")) (EVar "preludeModuleId")) (EBinOp "++" (EApp (EApp (EApp (EVar "cInits") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared")) (EApp (EApp (EApp (EVar "cInits") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CModInfo" (PVar "mid") PWild (PVar "cbinds") PWild (PVar "cells") (PVar "menv"))) (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "False")) (EVar "mid")) (EApp (EApp (EApp (EVar "cInits") (EVar "menv")) (EVar "cells")) (EVar "cbinds"))))) (EVar "mods"))) (DoExpr (EApp (EVar "cRootLocals") (EVar "mods")))))
(DTypeSig false "catalogShadowedIn" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "catalogShadowedIn" ((PVar "decls") (PVar "externNames")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "implMethodNames") (EVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "collectCtors") (EVar "decls"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "held")))) (EVar "externNames"))) (EVar "omEmpty")))))
(DTypeSig false "catalogRef" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "catalogRef" ((PVar "shadowed") (PCon "ERef" (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "n")))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (ELit (LString "runtime"))) (EBinOp "||" (EBinOp "/=" (EVar "x") (EVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "shadowed")))) (EApp (EApp (EVar "ERef") (EApp (EVar "runtimeExternSymbol") (EVar "n"))) (EApp (EVar "Global") (EVar "i"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "catalogRef" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "externAliases" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "externAliases" ((PVar "named") (PVar "externs")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "v"))) (ETuple (EApp (EVar "runtimeExternSymbol") (EVar "n")) (EVar "v")))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "named") (EVar "n")))) (EVar "externs"))))
(DTypeSig false "cBuildModInfos" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e"))))))))))))))))
(DFunDef false "cBuildModInfos" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "globalFrame") (PVar "privateCells") (PVar "runtimeFrame") (PVar "coreSurface") (PVar "fulls") (PVar "exportsMap") (PVar "mods")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "fullsSoFar")) (ELam ((PVar "exportsSoFar")) (ELam ((PVar "pending")) (EMatch (EVar "pending") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) () (EBlock (DoLet false false (PVar "cbinds") (EApp (EApp (EVar "lowerGroupsWith") (EVar "facts")) (EVar "decls"))) (DoLet false false (PVar "cimpls") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsWithFacts") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "decls"))) (DoLet false false (PVar "modCtors") (EApp (EVar "collectCtors") (EVar "decls"))) (DoLet false false (PVar "localCells") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "cBindName")) (EVar "cbinds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modCtors")))) (EApp (EApp (EVar "foreignCells") (EVar "mid")) (EVar "decls")))) (DoLet false false (PVar "coreExports") (EApp (EApp (EApp (EVar "moduleCoreExports") (EVar "coreSurface")) (EVar "localCells")) (EVar "decls"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "importFrameOf") (EVar "coreExports")) (EApp (EApp (EApp (EApp (EVar "importsMapFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "mid")) (EVar "fullsSoFar")) (EVar "exportsSoFar"))) (EVar "decls"))) (DoLet false false (PVar "menv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "indexedFrame") (EVar "localCells")) (EApp (EVar "indexedFrame") (EVar "imports"))) (EApp (EApp (EApp (EVar "moduleGlobalFrames") (EVar "privateCells")) (EVar "globalFrame")) (EVar "decls"))) (EListLit (EVar "runtimeFrame"))))) (DoLet false false (PVar "exportsUnder") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleExports") (EVar "v")) (EVar "coreExports")) (EVar "exportsSoFar")) (EVar "globalFrame")) (EVar "localCells")) (EVar "decls")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CModInfo") (EVar "mid")) (EVar "decls")) (EVar "cbinds")) (EVar "cimpls")) (EVar "localCells")) (EVar "menv")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "withSubjectFull") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "mid")) (EApp (EVar "exportsUnder") (EVar "FullView"))) (EVar "fullsSoFar"))) (EBinOp "::" (ETuple (EVar "mid") (EApp (EVar "exportsUnder") (EVar "ExportedView"))) (EVar "exportsSoFar"))) (EVar "rest"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fulls")) (EVar "exportsMap")) (EVar "mods")))))
(DTypeSig false "cModImplValues" (TyFun (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "cModImplValues" ((PCon "CModInfo" PWild PWild PWild (PVar "cimpls") PWild (PVar "menv"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "cImplEntryValues") (EVar "menv"))) (EVar "cimpls")))
(DTypeSig false "cInstallModGroups" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "cInstallModGroups" ((PList)) (ELit LUnit))
(DFunDef false "cInstallModGroups" ((PCons (PCon "CModInfo" PWild (PVar "decls") (PVar "cbinds") PWild (PVar "cells") (PVar "menv")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "cInstallTopGroups") (EVar "menv")) (EVar "cells")) (EVar "cbinds"))) (DoLet false false PWild (EMatch (EVar "menv") (arm (PCon "EvalEnv" PWild (PCons (PVar "localFrame") PWild)) () (EApp (EApp (EVar "installFrameConsts") (EVar "localFrame")) (EApp (EVar "collectCtors") (EVar "decls")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "module environment has no local frame")))))) (DoExpr (EApp (EVar "cInstallModGroups") (EVar "rest")))))
(DTypeSig false "cRootLocals" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "cRootLocals" ((PList)) (EListLit))
(DFunDef false "cRootLocals" ((PList (PCon "CModInfo" PWild PWild PWild PWild (PVar "cells") PWild))) (EApp (EApp (EMethodRef "map") (EVar "cellResult")) (EVar "cells")))
(DFunDef false "cRootLocals" ((PCons PWild (PVar "rest"))) (EApp (EVar "cRootLocals") (EVar "rest")))
(DTypeSig true "cevalModulesOutput" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String"))))
(DFunDef false "cevalModulesOutput" ((PVar "preludeDecls") (PVar "modules")) (EApp (EApp (EApp (EVar "cevalModulesOutputFacts") (EVar "emptyFacts")) (EVar "preludeDecls")) (EVar "modules")))
(DTypeSig true "cevalModulesOutputFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))))
(DFunDef false "cevalModulesOutputFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EVar "cevalModules") (EVar "facts")) (EVar "preludeDecls")) (EVar "modules"))) (DoLet false false PWild (EApp (EVar "cRunMainForEffect") (EVar "binds"))) (DoExpr (EApp (EVar "readOutput") (ELit LUnit)))))
