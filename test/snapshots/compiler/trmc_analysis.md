# META
source_lines=1764
stages=DESUGAR,MARK
# SOURCE
-- TRMC eligibility analysis (TRMC-DESIGN.md §"Phase 1 scope" + §"Backend portability").
-- The BACKEND-AGNOSTIC structural analysis that decides whether a function is
-- tail-recursion-modulo-cons eligible.  Lifted out of `llvm_emit.mdk` (WASMGC-TRMC-DESIGN.md
-- §5/§7-Stage-0) so BOTH the LLVM backend (`llvm_emit.mdk`) and the WasmGC backend
-- (`wasm_emit.mdk`, Stage 1+) share one analysis.  The ctor lookups (`isCtor`/`ctorArity`)
-- are PARAMETERIZED as `(ic : String -> Bool)` / `(ar : String -> Int)` so this
-- module carries no backend-specific emit state.  The EMIT (destination-passing loop) stays
-- backend-specific and lives in each emitter.

import frontend.ast.{Pat(..), Route(..), Addr(..), Lit(..)}
import ir.core_walk.{foldExpr, patBinders, stmtExpr}
import ir.core_ir.{
  CExpr(..),
  MethodEvidence(..),
  givenNames,
  instanceWord,
  CField(..),
  CBind(..),
  CClause(..),
  CStmt(..),
  CArm(..),
  CGuard(..),
  CImplEntry(..),
  CImplBody(..),
  entryBody,
  leadingDictParams,
}
import support.util.{
  lenKey,
  contains,
  listLen,
  filterList,
  reverseL,
  anyList,
  isNonEmptyL,
  dedup,
}
-- #1029: the (b′) dispatch-group detection below indexes its per-member and
-- per-leaf lookups through `OrdMap` (a `List` is not a set and not a map — see
-- compiler/AGENTS.md).  The keys are the fn NAMES already in hand, so no key
-- projection allocates.
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omLookup,
  omHasKey,
  omDelete,
  omSize,
  omFromNames,
  omFromPairs,
  omKeys,
}
import support.scc.{tarjanSCCs}

-- How the eligible function refers to ITSELF in a tail self-call.  A top-level
-- define recurses by NAME (`CVar self`); a dispatched instance method (Phase 2
-- B-dispatch — stdlib `map`/`filterMap`) recurses via a `CMethod method (RKey key)`
-- node, [key] its instance's canonical key, where the method NAME is invisible to
-- `freeVars` — so the self-walk MUST be SelfRef-aware, not freeVars-based, or a
-- non-tail `CMethod` self-recursion is silently accepted and MISCOMPILED
-- (TRMC-DESIGN §"SAFETY-CRITICAL").
--
-- A `SelfByMethod`'s Int is the define's count of leading dictionary parameters
-- when it is an inherited default's entry, whose self-call supplies them only
-- implicitly (see `isSelfSatApp`); 0 for any other define.
public export data SelfRef = SelfByVar String | SelfByMethod String String Int

-- ── pure structural helpers (CExpr free-variable + application analysis) ─────
-- Backend-agnostic; relocated here so the analysis is self-contained (the emitters
-- re-import them).

export
flattenApp : CExpr -> List CExpr -> (CExpr, List CExpr)
flattenApp (CApp f args _) acc = flattenApp f (args ++ acc)
flattenApp (CStatic e) acc = flattenApp e acc
flattenApp hd acc = (hd, acc)

-- ── small list helpers ────────────────────────────────────────────
export
lengthS : List a -> Int
lengthS [] = 0
lengthS (_ :: xs) = 1 + lengthS xs

-- the names [ex] reads that the list [b] does not bind
export
freeVars : List String -> CExpr -> List String
freeVars b ex = freeVarsIn (omFromNames b omEmpty) ex

-- [freeVars] over a set of bound names: membership is one lookup, not a list scan
freeVarsIn : OrdMap Unit -> CExpr -> List String
freeVarsIn _ (CLit _) = []
freeVarsIn b (CVar x _) = if omHasKey x b then [] else [x]
freeVarsIn b (CApp f args _) = freeVarsIn b f ++ flatMap (freeVarsIn b) args
freeVarsIn b (CLam ps body) =
  freeVarsIn (omFromNames (flatMap patBinders ps) b) body
freeVarsIn b (CLet recF pat e1 e2) =
  let b2 = omFromNames (patBinders pat) b
  let fe1 = if recF then freeVarsIn b2 e1 else freeVarsIn b e1
  fe1 ++ freeVarsIn b2 e2
freeVarsIn b (CLetGroup binds body) =
  let b2 = omFromNames (bindNames binds) b
  freeVarsBinds b2 binds ++ freeVarsIn b2 body
freeVarsIn b (CBlock stmts) = freeVarsStmts b stmts
freeVarsIn b (CIf c t f) = freeVarsIn b c ++ freeVarsIn b t ++ freeVarsIn b f
freeVarsIn b (CBinPrim _ l r _ _) = freeVarsIn b l ++ freeVarsIn b r
freeVarsIn b (CUnOp _ x _ _) = freeVarsIn b x
freeVarsIn b (CMatch scrut arms) = freeVarsIn b scrut ++ freeVarsArms b arms
freeVarsIn b (CDecision scrut arms _) =
  freeVarsIn b scrut ++ freeVarsArms b arms
freeVarsIn b (CTuple es) = freeVarsList b es
freeVarsIn b (CList es) = freeVarsList b es
freeVarsIn b (CRangeList lo hi _) = freeVarsIn b lo ++ freeVarsIn b hi
freeVarsIn b (CRecord _ fields) = freeVarsFields b fields
freeVarsIn b (CFieldAccess ex _ _ _) = freeVarsIn b ex
freeVarsIn b (CRecordUpdate _ base updates) =
  freeVarsIn b base ++ freeVarsFields b updates
freeVarsIn b (CVariantUpdate _ base updates) =
  freeVarsIn b base ++ freeVarsFields b updates
freeVarsIn b (CArray es) = freeVarsList b es
freeVarsIn b (CRangeArray lo hi _) = freeVarsIn b lo ++ freeVarsIn b hi
freeVarsIn b (CMethod _ (MethodEvidence _ _ route implRoutes methRoutes)) =
  freeGivens b (route :: implRoutes ++ methRoutes)
-- The head names a local closure when a let binder abstracted dictionaries.
freeVarsIn b (CDict n routes) =
  (if omHasKey n b then [] else [n]) ++ freeGivens b routes
freeVarsIn b (CStatic e) = freeVarsIn b e

-- the given dictionary names [routes] read that [b] does not bind
export
freeGivens : OrdMap Unit -> List Route -> List String
freeGivens b routes =
  filterList (d => not (omHasKey d b)) (flatMap givenNames routes)

export
freeVarsFields : OrdMap Unit -> List CField -> List String
freeVarsFields _ [] = []
freeVarsFields b ((CField _ _ ex) :: rest) =
  freeVarsIn b ex ++ freeVarsFields b rest

export
freeVarsList : OrdMap Unit -> List CExpr -> List String
freeVarsList _ [] = []
freeVarsList b (e :: rest) = freeVarsIn b e ++ freeVarsList b rest

export
freeVarsArms : OrdMap Unit -> List CArm -> List String
freeVarsArms _ [] = []
freeVarsArms b ((CArm pat guards body) :: rest) =
  let (gfree, b2) = freeVarsGuards (omFromNames (patBinders pat) b) guards
  gfree ++ freeVarsIn b2 body ++ freeVarsArms b rest
freeVarsArms b ((CArmAlt pat guards _) :: rest) =
  fst (freeVarsGuards (omFromNames (patBinders pat) b) guards)
    ++ freeVarsArms b rest

-- Free variables of a guard chain plus the binder set it leaves for the arm body:
-- a `CGBind` pattern binds only the later guards and the body.
freeVarsGuards : OrdMap Unit -> List CGuard -> (List String, OrdMap Unit)
freeVarsGuards b [] = ([], b)
freeVarsGuards b ((CGBool g) :: rest) =
  let (fs, b2) = freeVarsGuards b rest
  (freeVarsIn b g ++ fs, b2)
freeVarsGuards b ((CGBind p e) :: rest) =
  let (fs, b2) = freeVarsGuards (omFromNames (patBinders p) b) rest
  (freeVarsIn b e ++ fs, b2)

export
freeVarsStmts : OrdMap Unit -> List CStmt -> List String
freeVarsStmts _ [] = []
freeVarsStmts b ((CSExpr ex) :: rest) = freeVarsIn b ex ++ freeVarsStmts b rest
freeVarsStmts b ((CSLet _ pat ex) :: rest) =
  freeVarsIn b ex ++ freeVarsStmts (omFromNames (patBinders pat) b) rest
freeVarsStmts b ((CSAssign _ ex) :: rest) =
  freeVarsIn b ex ++ freeVarsStmts b rest

export
freeVarsBinds : OrdMap Unit -> List CBind -> List String
freeVarsBinds _ [] = []
freeVarsBinds b ((CBind _ clauses _ _) :: rest) =
  freeVarsClauses b clauses ++ freeVarsBinds b rest

-- A CLetGroup's names are already present in [b]. Each clause adds its own
-- parameter bindings independently: they are local to that clause, while an
-- outer value or dictionary mentioned by any clause is free in the group.
-- An enclosing lambda must capture these names even when the group body does
-- not refer to them directly.
export
freeVarsClauses : OrdMap Unit -> List CClause -> List String
freeVarsClauses _ [] = []
freeVarsClauses b ((CClause pats body) :: rest) =
  freeVarsIn (omFromNames (flatMap patBinders pats) b) body
    ++ freeVarsClauses b rest

export
bindNames : List CBind -> List String
bindNames bs = map bindName bs

export
bindName : CBind -> String
bindName (CBind name _ _ _) = name

-- ── TRMC eligibility analysis (TRMC-DESIGN.md §"Phase 1 scope") ──────────────
-- A function `self` of `arity` is TRMC-eligible when every clause body descends
-- (through CIf / CLet / CLetGroup tail wrappers) to leaves that are EITHER a
-- base/other leaf with NO self-call, OR an eligible cons-tail leaf
-- `CBinPrim "::" head (self-call)` where the tail is a SATURATED self CApp-spine
-- and `head` contains no self-call.  At least one cons-tail leaf must exist (else
-- there is nothing to transform).  Any self-call OUTSIDE a cons-tail leaf
-- DISQUALIFIES the whole function (we cannot prove the loop preserves it) → fall
-- back to the current stack-growing codegen.  Structural + deterministic, so
-- interp- and native-emit produce identical IR (fixpoint holds by construction).
-- `ic`/`ar` are the (backend-neutral) ctor lookups (`isCtor`/`ctorArity`).
export
trmcEligible : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  List (List Pat, CExpr) ->
  Bool
trmcEligible ic ar self arity clauses =
  trmcClausesOk ic ar self arity clauses && trmcAnyCons ic ar self arity clauses

-- every clause body is TRMC-safe (no misplaced self-call).
export
trmcClausesOk : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  List (List Pat, CExpr) ->
  Bool
trmcClausesOk ic ar self arity xs0 = go xs0
  where
    go [] = True
    go ((_, body) :: rest) = trmcBodyOk ic ar self arity body && go rest

-- at least one clause has an eligible cons/ctor-tail leaf.
export
trmcAnyCons : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  List (List Pat, CExpr) ->
  Bool
trmcAnyCons ic ar self arity xs0 = go xs0
  where
    go [] = False
    go ((_, body) :: rest) = trmcBodyHasCons ic ar self arity body || go rest

-- a tail expr is TRMC-safe: descend through CIf/CLet/CLetGroup wrappers; at a
-- leaf, either it is an eligible ctor-tail (`Ctor f… (self-call)`, the LAST field
-- is the self-call and every other field self-free) or it contains no self-call
-- at all.  A self-call anywhere else fails.  "Self-free" is SelfRef-directed:
-- `selfFree` (freeVars for SelfByVar; the CMethod-aware `mentionsSelfMethod` walk
-- for SelfByMethod — `freeVars` is BLIND to the method name, so a dispatched self
-- recursion outside an eligible tail leaf MUST be caught here, TRMC-DESIGN
-- §"SAFETY-CRITICAL", or it is silently accepted and MISCOMPILED).
export
trmcBodyOk : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  CExpr ->
  Bool
trmcBodyOk ic ar self arity ex0 = go ex0
  where
    go (CIf c t f) = selfFree self c && go t && go f
    go (CLet _ _ rhs b) = selfFree self rhs && go b
    go (CLetGroup binds b) = not (selfRefersToBinds self binds) && go b
    -- B-match-descent (TRMC-DESIGN §"Phase 2 sub-part 3"): a tail-position decision
    -- tree (CDecision — `lowerMatch` lowers a constructor/list/tuple/literal match to
    -- this; a non-treeable CMatch has NO emit arm and is left to disqualify) is
    -- descended — the SCRUTINEE must be self-free (it is evaluated eagerly, not in the
    -- loop's destination-passing position), and every arm body must itself be TRMC-safe
    -- in tail position.  An arm body may be a cons/ctor-tail leaf, a self-free base, OR
    -- the new F3 plain-tail self-call leaf (`None => self …` — iterate on a shorter
    -- list, build no cell).  Any self-call in a NON-tail position inside an arm is
    -- caught by `trmcBodyOk`'s leaf check (`selfFree` is SelfRef-directed, so a
    -- dispatched self-recursion is not blind).
    go (CDecision scrut arms _) =
      selfFree self scrut && trmcArmsOk ic ar self arity arms
    go ex =
      if isCtorTail ic ar self arity ex then
        True
      else if isSelfSatApp self arity ex then
        True
      else
        selfFree self ex

-- every match-arm body is TRMC-safe in tail position (guards must be self-free —
-- a self-call inside a guard would run outside the loop's tail position).
export
trmcArmsOk : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  List CArm ->
  Bool
trmcArmsOk ic ar self arity xs0 = go xs0
  where
    go [] = True
    go ((CArm _ guards body) :: rest) =
      trmcGuardsSelfFree self guards
        && trmcBodyOk ic ar self arity body
        && go rest
    go ((CArmAlt _ guards _) :: rest) =
      trmcGuardsSelfFree self guards && go rest

-- every guard expr is self-free (guards run before the arm body, not in tail
-- position — a self-call there can't be a tail leaf).
export
trmcGuardsSelfFree : SelfRef -> List CGuard -> Bool
trmcGuardsSelfFree _ [] = True
trmcGuardsSelfFree self ((CGBool c) :: rest) =
  selfFree self c && trmcGuardsSelfFree self rest
trmcGuardsSelfFree self ((CGBind _ c) :: rest) =
  selfFree self c && trmcGuardsSelfFree self rest

-- does a tail expr (under the same wrappers) reach an eligible ctor-tail leaf?
-- (The plain-tail self-call leaf is NOT a "cons" — it builds no cell — so it does
-- not satisfy trmcAnyCons; a function whose ONLY self-calls are plain-tail (pure
-- tail recursion) is left to the musttail path, not TRMC.  At least one cons/ctor
-- tail must exist to warrant the destination-passing loop.)
export
trmcBodyHasCons : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  CExpr ->
  Bool
trmcBodyHasCons ic ar self arity ex0 = go ex0
  where
    go (CIf _ t f) = go t || go f
    go (CLet _ _ _ b) = go b
    go (CLetGroup _ b) = go b
    go (CDecision _ arms _) = trmcArmsHaveCons ic ar self arity arms
    go ex = isCtorTail ic ar self arity ex

export
trmcArmsHaveCons : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  List CArm ->
  Bool
trmcArmsHaveCons ic ar self arity xs0 = go xs0
  where
    go [] = False
    go ((CArm _ _ body) :: rest) =
      trmcBodyHasCons ic ar self arity body || go rest
    go ((CArmAlt _ _ _) :: rest) = go rest

-- the eligible ctor-tail shape (Phase 2 Axis A — general single-constructor
-- LAST-field TMC).  Two cases, both: the LAST field is a SATURATED self-recursive
-- spine (head==self, exactly `arity` args), every OTHER field self-free.
--   • `CBinPrim "::" head tail` — the `::`/Cons special case (never flattens to a
--     `CVar` head): field0=head (self-free), last field=tail (the self-call).
--   • a saturated ctor app `Ctor f0 f1 … (self …)`: flattenApp head is `CVar ctor`
--     with `isCtor`, exactly `ctorArity` fields, `ctorArity ≥ 1`, the LAST field a
--     saturated self-call, every other field self-free.
-- `self` is a SelfRef: SelfByVar (top-level define) → the self-call spine head is
-- `CVar self`; SelfByMethod (Phase 2 B-dispatch) → `CMethod method (RKey tag) …`.
export
isCtorTail : (String -> Bool) ->
  (String -> Int) ->
  SelfRef ->
  Int ->
  CExpr ->
  Bool
isCtorTail _ _ self arity (CBinPrim "::" head tail _ _) =
  selfFree self head && isSelfSatApp self arity tail
isCtorTail ic ar self arity ex = match flattenApp ex []
  (CVar ctor _, fields) =>
    if ic ctor && lengthS fields == ar ctor && ar ctor >= 1 then
      ctorTailFieldsOk self arity fields
    else
      False
  _ => False

-- the field list of a saturated ctor app is TRMC-eligible: the LAST field is the
-- saturated self-call (`isSelfSatApp`), every OTHER (leading) field is self-free.
export
ctorTailFieldsOk : SelfRef -> Int -> List CExpr -> Bool
ctorTailFieldsOk self arity fields = match splitLastF fields
  Some (lead, last) => allSelfFreeF self lead && isSelfSatApp self arity last
  None => False

export
allSelfFreeF : SelfRef -> List CExpr -> Bool
allSelfFreeF _ [] = True
allSelfFreeF self (x :: rest) = selfFree self x && allSelfFreeF self rest

-- split a non-empty list into (leading elements, last element).
export
splitLastF : List a -> Option (List a, a)
splitLastF [] = None
splitLastF [x] = Some ([], x)
splitLastF (x :: rest) =
  map ((lead, last) => (x :: lead, last)) (splitLastF rest)

-- `ex` is a SATURATED self-call at the LOWERED `arity`.  SelfByVar: a
-- `CVar self`-headed spine (`arity` value args), or — F2(b) shape (a) — a
-- `CDict self routes`-headed spine, where the routes stand for the define's own
-- leading `$dict` params (emitDictApp prepends one word per route), so
-- saturation is `|args| + |routes| == arity` and every route must be a
-- FORWARDED dict (`dictRoutesForwarded` — Medaka has no polymorphic recursion,
-- so a self-call's witnesses are the define's own dict params by identity; a
-- non-forwarded shape would break the loop's dict-slots-are-invariant emit).
-- SelfByMethod: a `CMethod method (RKey tag) …`-headed spine (the dispatched
-- recursive call post-restampIface — the only shape that lowers to a direct
-- `@mdk_impl_<tag>_<method>` recursion).  An inherited default's entry
-- (`CImplDefault`) also takes its method-level dictionaries and its receiver ahead
-- of `arity`'s value slots; its self-call passes those unchanged (forwarded
-- method-level dictionaries, and the receiver rebuilt from its own fields,
-- `core_ir_lower.specializeRow`), so its value arguments saturate it.
export
isSelfSatApp : SelfRef -> Int -> CExpr -> Bool
isSelfSatApp self arity ex = match flattenApp ex []
  (CDict f routes, args) =>
    isSelfHead self (CDict f routes)
      && dictRoutesForwarded routes
      && listLen args + listLen routes == arity
  (hd, args) =>
    isSelfHead self hd
      && (listLen args == arity || receiverSaturated self arity hd args)

receiverSaturated : SelfRef -> Int -> CExpr -> List CExpr -> Bool
receiverSaturated (SelfByMethod _ _ n) arity hd args =
  n > 0 && receiverDictCount hd == n && listLen args + n == arity
receiverSaturated _ _ _ _ = False

-- the dictionaries a self-call to an inherited default's entry passes, when they are
-- the entry's own (its method-level dictionaries forwarded, and a receiver whose
-- supers and `requires` are its own fields in order); 0 for any other call, which
-- no value-arity count then saturates
receiverDictCount : CExpr -> Int
receiverDictCount (CMethod _ (MethodEvidence _ _ (RKey _ _ sups) implRoutes methRoutes)) =
  if dictRoutesForwarded methRoutes && ownFields (sups ++ implRoutes) 0 "" then
    listLen methRoutes + 1
  else
    0
receiverDictCount _ = 0

-- `RProj (RDict r) [i]` for i = from, from + 1, … over one dictionary `r`
ownFields : List Route -> Int -> String -> Bool
ownFields [] _ _ = True
ownFields ((RProj (RDict r) [i]) :: rest) from recv =
  i == from && (recv == "" || r == recv) && ownFields rest (from + 1) r
ownFields _ _ _ = False

-- is `hd` the head of a self-call for this SelfRef?  A top-level define with a
-- constrained scheme occurs as `CDict self routes` (dict_pass), NOT `CVar self`.
export
isSelfHead : SelfRef -> CExpr -> Bool
isSelfHead (SelfByVar self) (CVar f _) = f == self
isSelfHead (SelfByVar self) (CDict f _) = f == self
isSelfHead (SelfByMethod method tag _) (CMethod m (MethodEvidence _ _ route _ _)) =
  m == method && instanceWord route == Some tag
isSelfHead _ _ = False

-- every route is a forwarded dict param (`RDict`/`RDictFwd`) — the only shapes a
-- monomorphic self-recursion produces.  RKey/RNone would mean a concrete
-- or rebound witness; reject (the TMC loop leaves the dict slots untouched).
dictRoutesForwarded : List Route -> Bool
dictRoutesForwarded [] = True
dictRoutesForwarded ((RDict _) :: rest) = dictRoutesForwarded rest
dictRoutesForwarded ((RDictFwd _) :: rest) = dictRoutesForwarded rest
dictRoutesForwarded _ = False

-- `ex` contains NO free reference to `self`.  SelfByVar: freeVars (a CVar name)
-- PLUS the CDict-aware walk — `freeVars (CDict f routes)` returns only the route
-- dict names, so a CONSTRAINED define's self-occurrence (`CDict self …`) is as
-- invisible to freeVars as a method name is, and must be caught structurally or
-- a dict-carrying self-recursion outside an eligible tail leaf is silently
-- accepted (the same hazard TRMC-DESIGN §"SAFETY-CRITICAL" records for CMethod).
-- SelfByMethod: the CMethod-aware walk.
export
selfFree : SelfRef -> CExpr -> Bool
selfFree (SelfByVar self) ex =
  not (contains self (freeVars [] ex)) && not (mentionsSelfDict self ex)
selfFree (SelfByMethod method tag _) ex = not (mentionsSelfMethod method tag ex)

-- does `ex` mention the self-method `method`@`tag` (a `CMethod method (RKey tag)`
-- occurrence) ANYWHERE in its tree?  This is the safety-critical disqualification:
-- `freeVars (CMethod …)` returns only the dict NAMES, so a dispatched self-call in
-- a NON-tail position is invisible to the freeVars-based `selfFree` and would be
-- wrongly accepted as "self-free" → the body TRMC-transformed → the non-tail self
-- recursion DROPPED → silent miscompile.  This full structural walk closes that.
export
mentionsSelfMethod : String -> String -> CExpr -> Bool
mentionsSelfMethod method tag x0 = go x0
  where
    go (CMethod m (MethodEvidence _ _ route _ _)) =
      m == method && instanceWord route == Some tag
    go (CApp f args _) = go f || anyList (mentionsSelfMethod method tag) args
    go (CLam _ b) = go b
    go (CLet _ _ rhs b) = go rhs || go b
    go (CLetGroup binds b) = mentionsSelfMethodBinds method tag binds || go b
    go (CBlock stmts) = mentionsSelfMethodStmts method tag stmts
    go (CIf c t f) = go c || go t || go f
    go (CBinPrim _ l r _ _) = go l || go r
    go (CUnOp _ x _ _) = go x
    go (CMatch s arms) = go s || mentionsSelfMethodArms method tag arms
    go (CDecision s arms _) = go s || mentionsSelfMethodArms method tag arms
    go (CTuple xs) = mentionsSelfMethodList method tag xs
    go (CList xs) = mentionsSelfMethodList method tag xs
    go (CArray xs) = mentionsSelfMethodList method tag xs
    go (CRangeList lo hi _) = go lo || go hi
    go (CRangeArray lo hi _) = go lo || go hi
    go (CRecord _ fields) = mentionsSelfMethodFields method tag fields
    go (CFieldAccess ex _ _ _) = go ex
    go (CRecordUpdate _ base ups) =
      go base || mentionsSelfMethodFields method tag ups
    go (CVariantUpdate _ base ups) =
      go base || mentionsSelfMethodFields method tag ups
    go (CStatic e) = go e
    go (CLit _ | CVar _ _ | CDict _ _) = False

export
mentionsSelfMethodList : String -> String -> List CExpr -> Bool
mentionsSelfMethodList method tag xs0 = go xs0
  where
    go [] = False
    go (x :: rest) = mentionsSelfMethod method tag x || go rest

export
mentionsSelfMethodArms : String -> String -> List CArm -> Bool
mentionsSelfMethodArms method tag xs0 = go xs0
  where
    go [] = False
    go ((CArm _ guards body) :: rest) =
      mentionsSelfMethodGuards method tag guards
        || mentionsSelfMethod method tag body
        || go rest
    go ((CArmAlt _ guards _) :: rest) =
      mentionsSelfMethodGuards method tag guards || go rest

export
mentionsSelfMethodGuards : String -> String -> List CGuard -> Bool
mentionsSelfMethodGuards method tag xs0 = go xs0
  where
    go [] = False
    go ((CGBool c) :: rest) = mentionsSelfMethod method tag c || go rest
    go ((CGBind _ c) :: rest) = mentionsSelfMethod method tag c || go rest

export
mentionsSelfMethodFields : String -> String -> List CField -> Bool
mentionsSelfMethodFields method tag xs0 = go xs0
  where
    go [] = False
    go ((CField _ _ v) :: rest) = mentionsSelfMethod method tag v || go rest

export
mentionsSelfMethodStmts : String -> String -> List CStmt -> Bool
mentionsSelfMethodStmts method tag xs0 = go xs0
  where
    go [] = False
    go (s :: rest) = mentionsSelfMethodStmt method tag s || go rest

export
mentionsSelfMethodStmt : String -> String -> CStmt -> Bool
mentionsSelfMethodStmt method tag (CSExpr ex) = mentionsSelfMethod method tag ex
mentionsSelfMethodStmt method tag (CSLet _ _ ex) =
  mentionsSelfMethod method tag ex
mentionsSelfMethodStmt method tag (CSAssign _ ex) =
  mentionsSelfMethod method tag ex

export
mentionsSelfMethodBinds : String -> String -> List CBind -> Bool
mentionsSelfMethodBinds method tag xs0 = go xs0
  where
    go [] = False
    go ((CBind _ clauses _ _) :: rest) =
      mentionsSelfMethodClauses method tag clauses || go rest

export
mentionsSelfMethodClauses : String -> String -> List CClause -> Bool
mentionsSelfMethodClauses method tag xs0 = go xs0
  where
    go [] = False
    go ((CClause _ body) :: rest) =
      mentionsSelfMethod method tag body || go rest

-- does `ex` mention `self` as a `CDict self …` head ANYWHERE in its tree?  The
-- CDict analog of `mentionsSelfMethod` (same safety-critical role): `freeVars
-- (CDict f routes)` returns only the route dict names, never `f`, so a
-- constrained define's self-occurrence outside an eligible tail leaf is
-- invisible to the freeVars-based walk — this full structural walk closes that.
export
mentionsSelfDict : String -> CExpr -> Bool
mentionsSelfDict self (CDict f _) = f == self
mentionsSelfDict self (CApp f args _) =
  mentionsSelfDict self f || anyList (mentionsSelfDict self) args
mentionsSelfDict self (CLam _ b) = mentionsSelfDict self b
mentionsSelfDict self (CLet _ _ rhs b) =
  mentionsSelfDict self rhs || mentionsSelfDict self b
mentionsSelfDict self (CLetGroup binds b) =
  mentionsSelfDictBinds self binds || mentionsSelfDict self b
mentionsSelfDict self (CBlock stmts) = mentionsSelfDictStmts self stmts
mentionsSelfDict self (CIf c t f) =
  mentionsSelfDict self c || mentionsSelfDict self t || mentionsSelfDict self f
mentionsSelfDict self (CBinPrim _ l r _ _) =
  mentionsSelfDict self l || mentionsSelfDict self r
mentionsSelfDict self (CUnOp _ x _ _) = mentionsSelfDict self x
mentionsSelfDict self (CMatch s arms) =
  mentionsSelfDict self s || mentionsSelfDictArms self arms
mentionsSelfDict self (CDecision s arms _) =
  mentionsSelfDict self s || mentionsSelfDictArms self arms
mentionsSelfDict self (CTuple xs) = mentionsSelfDictList self xs
mentionsSelfDict self (CList xs) = mentionsSelfDictList self xs
mentionsSelfDict self (CArray xs) = mentionsSelfDictList self xs
mentionsSelfDict self (CRangeList lo hi _) =
  mentionsSelfDict self lo || mentionsSelfDict self hi
mentionsSelfDict self (CRangeArray lo hi _) =
  mentionsSelfDict self lo || mentionsSelfDict self hi
mentionsSelfDict self (CRecord _ fields) = mentionsSelfDictFields self fields
mentionsSelfDict self (CFieldAccess ex _ _ _) = mentionsSelfDict self ex
mentionsSelfDict self (CRecordUpdate _ base ups) =
  mentionsSelfDict self base || mentionsSelfDictFields self ups
mentionsSelfDict self (CVariantUpdate _ base ups) =
  mentionsSelfDict self base || mentionsSelfDictFields self ups
mentionsSelfDict self (CStatic e) = mentionsSelfDict self e
mentionsSelfDict _ (CLit _ | CVar _ _ | CMethod _ _) = False

mentionsSelfDictList : String -> List CExpr -> Bool
mentionsSelfDictList _ [] = False
mentionsSelfDictList self (x :: rest) =
  mentionsSelfDict self x || mentionsSelfDictList self rest

mentionsSelfDictArms : String -> List CArm -> Bool
mentionsSelfDictArms _ [] = False
mentionsSelfDictArms self ((CArm _ guards body) :: rest) =
  mentionsSelfDictGuards self guards
    || mentionsSelfDict self body
    || mentionsSelfDictArms self rest
mentionsSelfDictArms self ((CArmAlt _ guards _) :: rest) =
  mentionsSelfDictGuards self guards || mentionsSelfDictArms self rest

mentionsSelfDictGuards : String -> List CGuard -> Bool
mentionsSelfDictGuards _ [] = False
mentionsSelfDictGuards self ((CGBool c) :: rest) =
  mentionsSelfDict self c || mentionsSelfDictGuards self rest
mentionsSelfDictGuards self ((CGBind _ c) :: rest) =
  mentionsSelfDict self c || mentionsSelfDictGuards self rest

mentionsSelfDictFields : String -> List CField -> Bool
mentionsSelfDictFields _ [] = False
mentionsSelfDictFields self ((CField _ _ v) :: rest) =
  mentionsSelfDict self v || mentionsSelfDictFields self rest

mentionsSelfDictStmts : String -> List CStmt -> Bool
mentionsSelfDictStmts _ [] = False
mentionsSelfDictStmts self (s :: rest) =
  mentionsSelfDictStmt self s || mentionsSelfDictStmts self rest

mentionsSelfDictStmt : String -> CStmt -> Bool
mentionsSelfDictStmt self (CSExpr ex) = mentionsSelfDict self ex
mentionsSelfDictStmt self (CSLet _ _ ex) = mentionsSelfDict self ex
mentionsSelfDictStmt self (CSAssign _ ex) = mentionsSelfDict self ex

mentionsSelfDictBinds : String -> List CBind -> Bool
mentionsSelfDictBinds _ [] = False
mentionsSelfDictBinds self ((CBind _ clauses _ _) :: rest) =
  mentionsSelfDictClauses self clauses || mentionsSelfDictBinds self rest

mentionsSelfDictClauses : String -> List CClause -> Bool
mentionsSelfDictClauses _ [] = False
mentionsSelfDictClauses self ((CClause _ body) :: rest) =
  mentionsSelfDict self body || mentionsSelfDictClauses self rest

-- drop the first `n` elements — the emitters use this to skip a dict-carrying
-- self-call's LOOP-INVARIANT leading dict slots when storing recomputed args
-- (a CDict self-call's arg list covers only the VALUE params; the routes forward
-- the define's own dict params by identity, so those slots are never rewritten).
export
dropFirstN : Int -> List a -> List a
dropFirstN n xs
  | n <= 0 = xs
dropFirstN _ [] = []
dropFirstN n (_ :: rest) = dropFirstN (n - 1) rest

-- does any nullary let-group binding's RHS reference `self`?  (Only the nullary
-- shape is descendable here; a parametric where-helper that called `self` would
-- be a misplaced self-call, so treat a non-nullary binding conservatively too.)
export
selfRefersToBinds : SelfRef -> List CBind -> Bool
selfRefersToBinds _ [] = False
selfRefersToBinds self ((CBind _ [CClause [] rhs] _ _) :: rest) =
  not (selfFree self rhs) || selfRefersToBinds self rest
selfRefersToBinds self ((CBind _ clauses _ _) :: rest) =
  selfRefersToBindClauses self clauses || selfRefersToBinds self rest

export
selfRefersToBindClauses : SelfRef -> List CClause -> Bool
selfRefersToBindClauses _ [] = False
selfRefersToBindClauses self ((CClause _ body) :: rest) =
  not (selfFree self body) || selfRefersToBindClauses self rest

-- the recursion args of an eligible ctor-tail's self-call (the LAST field's
-- saturated self CApp-spine args).  Works for both the `::` form and a general
-- ctor app: the last field is always the self-call.
export
consTailArgs : CExpr -> List CExpr
consTailArgs (CBinPrim "::" _ tail _ _) = match flattenApp tail []
  (_, args) => args
consTailArgs ex = match flattenApp ex []
  (_, fields) => match splitLastF fields
    Some (_, last) => match flattenApp last []
      (_, args) => args
    None => []

-- the ctor NAME of an eligible ctor-tail leaf (`Cons` for the `::` form).
export
ctorTailName : CExpr -> String
ctorTailName (CBinPrim "::" _ _ _ _) = "Cons"
ctorTailName ex = match flattenApp ex []
  (CVar ctor _, _) => ctor
  _ => ""

-- #712: is this ctor-tail leaf the BUILT-IN list cons (`h :: t`), as opposed to a
-- user ctor application?  Both yield ctorTailName "Cons" when the user names a ctor
-- `Cons`, but only the `::` form is the reserved list cell (`$C_Cons`); a user
-- `Cons` resolves to the remapped `$CU_Cons`.  The WasmGC emitter's TRMC loop keys
-- the cons-cell struct id off this, since the ctor name alone can't distinguish them.
export
ctorTailIsCons : CExpr -> Bool
ctorTailIsCons (CBinPrim "::" _ _ _ _) = True
ctorTailIsCons _ = False

-- the LEADING (non-last) field exprs of an eligible ctor-tail leaf — the fields
-- that get stored into the cell (the last field is the destination link, not
-- stored).  For `::` this is `[head]`.
export
ctorTailLeadFields : CExpr -> List CExpr
ctorTailLeadFields (CBinPrim "::" head _ _ _) = [head]
ctorTailLeadFields ex = match flattenApp ex []
  (_, fields) => match splitLastF fields
    Some (lead, _) => lead
    None => []

-- the self-call's field INDEX within the ctor cell (0-based field index, i.e.
-- offset `8*(idx+1)`).  Axis A: always the LAST field ⇒ `arity-1`.  Kept COMPUTED
-- (not hardcoded "last") so Phase-2 F1(b) [self-call in any field] is a localized
-- detection patch — the emit already offsets by this index (TRMC-DESIGN F1(b) seam).
export
ctorTailSelfIdx : CExpr -> Int
ctorTailSelfIdx (CBinPrim "::" _ _ _ _) = 1
ctorTailSelfIdx ex = match flattenApp ex []
  (_, fields) => lengthS fields - 1

-- ════════════════════════════════════════════════════════════════════════════
-- Dispatch-graph (b′) TMC group DETECTION — WASMGC-TRMC-DESIGN §11/§12 Stage 3,
-- lifted out of `wasm_emit.mdk` (TMC-parity arc) so BOTH backends detect the
-- SAME groups by construction.  The lexer's per-token leaf does `tok :: scan …`:
-- the cons-target is the single dispatcher `scan`, NOT the leaf itself, so the
-- self-recursive analysis above never fires across the dispatch boundary.  A "TMC
-- group" is a set of functions tail-connected under an EXTERNAL-ENTRY root `R`
-- (`scan`, the layout family's entry), where every tail leaf is either
--   (1) a base case (no call to a group member), or
--   (2) a SPINE cons — a peeled chain of 1..N member-free heads bottoming in a
--       saturated call to ANY group member (the overflow site), or
--   (3) a saturated tail-call to another group member.
-- The EMIT stays backend-specific (wasm: per-group dest globals + return_call
-- loop; LLVM: the group inlined into one define with a local alloca dest).
--
-- The program-coupled lookups are PARAMETERIZED exactly like `trmcEligible`'s
-- ctor hooks, so this module carries no backend emit state:
--   `cf   : String -> String` — canonical fn name (bare→`core__` alias
--           resolution: wasm `canonFn`, LLVM `canonFnName`).
--   `isFn : String -> Bool`   — is a defined top-level fn.
--   `fa   : String -> Int`    — a top-level fn's declared arity; the
--           contract is wasm's `fnParamCountW`: -1 when not a known fn (an LLVM
--           hook returning 0-when-unknown would let a 0-arg call "saturate").
--   `s1   : String -> Int -> List CClause -> Bool` — "would the backend's
--           Stage-1 self-TMC already claim this fn?" (the v5 singleton check).
--           A hook while the backends' Stage-1 gates differ (wasm's uniform-ctor
--           gate); collapses to one shared predicate when that gate is retired.

-- A group's root, its members (the root included), and its entries: the non-root
-- members some bind or impl body outside the group references.  Each emitter gives
-- an entry its own callable definition that starts a fresh destination and then
-- runs the group from that member, as the root's does from the root.
public export data DispGroup = DispGroup String (List String) (List String)

-- the root / member / entry names of a group.
export
dispRootOf : DispGroup -> String
dispRootOf (DispGroup root _ _) = root

export
dispMembersOf : DispGroup -> List String
dispMembersOf (DispGroup _ members _) = members

export
dispEntriesOf : DispGroup -> List String
dispEntriesOf (DispGroup _ _ entries) = entries

-- look up which group (if any) a fn name belongs to.
export
dispGroupOf : List DispGroup -> String -> Option DispGroup
dispGroupOf [] _ = None
dispGroupOf ((grp@(DispGroup _ members _)) :: rest) name =
  if contains name members then Some grp else dispGroupOf rest name

-- ── clause/arm accessors shared by the detection and both emitters ───────────
export
clauseArityOf : List CClause -> Int
clauseArityOf ((CClause pats _) :: _) = listLen pats
clauseArityOf [] = 0

export
clauseBodyOf : CClause -> CExpr
clauseBodyOf (CClause _ body) = body

export
armBody : CArm -> CExpr
armBody (CArm _ _ body) = body
-- an or-pattern candidate has no body of its own: its owner arm carries it
armBody (CArmAlt _ _ _) = CLit LUnit

-- only ordinary bool guards (a refutable guard binder would complicate the leaf
-- rewrite — reject the group).
export
allBoolGuards : List CGuard -> Bool
allBoolGuards [] = True
allBoolGuards ((CGBool _) :: rest) = allBoolGuards rest
allBoolGuards _ = False

export
lastStmtExpr : List CStmt -> Option CExpr
lastStmtExpr [] = None
lastStmtExpr [CSExpr ex] = Some ex
lastStmtExpr (_ :: rest) = lastStmtExpr rest

-- ── Stage-1 / impl-path dict gate (F2(b), shape (a)) ─────────────────────────
-- A dict-CARRYING self-recursive bind IS TMC-admissible: the self-call is a
-- saturated CApp at the LOWERED arity (so `isSelfSatApp` already matches it),
-- and Medaka has no polymorphic recursion, so the dict argument is forwarded
-- like any other loop-slot value (the generic arg-recompute path stores it back
-- each iteration — correct even for a hypothetical changing dict).  The one
-- structural requirement is that every clause binds the SAME number of leading
-- `$dict…` params, so the positional slot protocol is consistent across the
-- clause-dispatch tree; a non-uniform count rejects.  An eta-reshaped binding
-- (`$eta` params appended AFTER the dict) keeps declining on its own: its body's
-- self-call is no longer saturated at the new arity, so `trmcEligible` fails.
export
dictCountUniform : List (List Pat) -> Bool
dictCountUniform [] = True
dictCountUniform (pats :: rest) =
  dictCountUniformGo (leadingDictParams pats) rest

dictCountUniformGo : Int -> List (List Pat) -> Bool
dictCountUniformGo _ [] = True
dictCountUniformGo n (pats :: rest) =
  leadingDictParams pats == n && dictCountUniformGo n rest

-- the self-reference of a dispatched impl group, whose first clause binds [pats]
export
methodSelf : String -> String -> List Pat -> SelfRef
methodSelf method key pats = SelfByMethod method key (leadingDictParams pats)

-- CClause-shaped wrapper (the wasm emitter's clause representation).
export
dictUniformClauses : List CClause -> Bool
dictUniformClauses clauses = dictCountUniform (map clausePatsOf clauses)

clausePatsOf : CClause -> List Pat
clausePatsOf (CClause pats _) = pats

-- (pats, body)-pair wrapper (the LLVM emitter's clause representation).
export
dictUniformPairs : List (List Pat, CExpr) -> Bool
dictUniformPairs pairs = dictCountUniform (map pairPatsOf pairs)

pairPatsOf : (List Pat, CExpr) -> List Pat
pairPatsOf (pats, _) = pats

-- ── the detection entry point ─────────────────────────────────────────────────
-- Try to grow a (b′) group rooted at each candidate root `R`, greedy in bind
-- order (deterministic; groups are disjoint by v7).  `binds` = the user fn binds
-- (candidate roots/members); `allBinds` = ALL binds (fn + value — the
-- external-entry check must see references from value-bind bodies too); `impls`
-- = the lowered impl/default entries (their bodies can call into a group).
export
detectDispatchGroups : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  (String -> Int -> List CClause -> Bool) ->
  List CBind ->
  List CBind ->
  List CImplEntry ->
  List DispGroup
detectDispatchGroups cf isFn fa s1 binds allBinds impls =
  -- pass 0: global tables.  `consTargets` = the bottom callee of every peeled
  -- tail spine cons (root-candidacy pre-gate: only a fn somebody conses onto can
  -- anchor a spine; a family whose external entry is never itself a cons target
  -- is out of scope — documented residual).  `headsMap` = per-bind referenced
  -- heads over ALL binds (fn + value); `implHeads` = the same over impl bodies.
  --
  -- #1029: `fnSet`/`bindIx`/`consTargets` are the SAME tables the old
  -- code carried as `List`s, built once here as `OrdMap`s.  Every one of them was
  -- probed once per worklist step or once per tail LEAF, i.e. O(P) inside two
  -- nested loops — the near-cubic this file shipped.  Nothing here is a new
  -- table: the keys are the bind names the pass already computed.
  let fnSet = omFromNames (map bindName binds) omEmpty
  let bindIx = omFromPairs (reverseL (map (b => (bindName b, b)) binds)) omEmpty
  let consTargets =
    omFromNames
      (flatMap (b => dispBindConsTargets cf isFn fa fnSet b) binds)
      omEmpty
  let varHeads = map (b => (bindName b, dedup (dispBindHeads cf b))) allBinds
  -- The helper walk of v3 follows plain references alone.  An entry
  -- (v4) is any reference, one that passes dictionaries included.
  let headsMap =
    varHeads ++ map (b => (bindName b, dispBindDictHeads cf b)) allBinds
  let implHeads =
    dedup
      (flatMap (e => dispImplEntryHeads cf e) impls
        ++ flatMap (e => dictHeads cf (entryBody e)) impls)
  dispDetectGo
    cf
    isFn
    fa
    s1
    fnSet
    bindIx
    headsMap
    (helperGraph varHeads)
    implHeads
    consTargets
    binds
    []
    omEmpty
    omEmpty

-- `claimed` = the running member set of every ACCEPTED group (v7 disjointness).
-- `doomed`  = fns PROVEN to tail-reach a claimed fn, so no group containing one can
--             ever validate.  See dispMarkDoomed: it is what makes the growth walk
--             linear in the number of candidate roots instead of quadratic (#1029).
dispDetectGo : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  (String -> Int -> List CClause -> Bool) ->
  OrdMap Unit ->
  OrdMap CBind ->
  List (String, List String) ->
  HelperGraph ->
  List String ->
  OrdMap Unit ->
  List CBind ->
  List DispGroup ->
  OrdMap Unit ->
  OrdMap Unit ->
  List DispGroup
-- Bound: a where-local go would take 14 parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
dispDetectGo _ _ _ _ _ _ _ _ _ _ [] accepted _ _ = reverseL accepted
dispDetectGo cf isFn fa s1 fnSet bindIx headsMap graph implHeads consTargets (b :: rest) accepted claimed doomed =
  match (dispTryRoot
    cf
    isFn
    fa
    s1
    fnSet
    bindIx
    headsMap
    graph
    implHeads
    consTargets
    claimed
    doomed
    b)
    (Some grp, doomed2) =>
      dispDetectGo
        cf
        isFn
        fa
        s1
        fnSet
        bindIx
        headsMap
        graph
        implHeads
        consTargets
        rest
        (grp :: accepted)
        (omFromNames (dispMembersOf grp) claimed)
        doomed2
    (None, doomed2) =>
      dispDetectGo
        cf
        isFn
        fa
        s1
        fnSet
        bindIx
        headsMap
        graph
        implHeads
        consTargets
        rest
        accepted
        claimed
        doomed2

-- the bind's group if it roots a valid one, else None — plus the (possibly extended)
-- `doomed` set.  `claimed` replaces the old `flatMap dispMembersOf accepted`, which
-- rebuilt that whole list once per candidate root.
dispTryRoot : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  (String -> Int -> List CClause -> Bool) ->
  OrdMap Unit ->
  OrdMap CBind ->
  List (String, List String) ->
  HelperGraph ->
  List String ->
  OrdMap Unit ->
  OrdMap Unit ->
  OrdMap Unit ->
  CBind ->
  (Option DispGroup, OrdMap Unit)
dispTryRoot cf isFn fa s1 fnSet bindIx headsMap graph implHeads consTargets claimed doomed (CBind root clauses _ _) =
  let arity = clauseArityOf clauses
  if arity > 0
    && dictUniformClauses clauses
    && omHasKey root consTargets
    && not (omHasKey root claimed)
    && not
      (omHasKey
        root
        doomed) then match (dispGrow
    cf
    isFn
    fa
    bindIx
    fnSet
    claimed
    root
    [root]
    []
    [root]
    (omInsert root () omEmpty)
    omEmpty
    doomed)
    (Some members, doomed2) => (
      dispValidate
        cf
        isFn
        fa
        s1
        bindIx
        headsMap
        graph
        implHeads
        claimed
        root
        arity
        clauses
        members,
      doomed2,
    )
    (None, doomed2) => (None, doomed2)
  else
    (None, doomed)

-- the post-growth soundness checks.  Some ⇒ accept; None ⇒ no transform.
--   v2 the group builds a Cons spine somewhere;
--   v3 member bodies reference group fns ONLY on the sanctioned tail edges (the
--      bare tail callee / the spine-cons bottom callee) — every OTHER referenced
--      head, expanded TRANSITIVELY through top-level helpers, must stay outside
--      the group (a mid-spine re-entry corrupts the in-flight destination);
--   v4 a non-root member a bind or impl body outside the group references is
--      recorded as an entry, not rejected (the emitters give it its own definition);
--   v5 a Stage-1-claimable singleton stays with Stage-1 (its local-dest loop
--      needs no group machinery at all);
--   v7 groups are disjoint (a claimed member is never re-grouped).
dispValidate : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  (String -> Int -> List CClause -> Bool) ->
  OrdMap CBind ->
  List (String, List String) ->
  HelperGraph ->
  List String ->
  OrdMap Unit ->
  String ->
  Int ->
  List CClause ->
  List String ->
  Option DispGroup
dispValidate cf isFn fa s1 bindIx headsMap graph implHeads claimed root arity clauses members =
  if anyList (m => omHasKey m claimed) members then
    None
  else
    let memberSet = omFromNames members omEmpty
    if not (dispGroupHasSpineCons cf isFn fa bindIx memberSet members) then
      None
    else if members == [root] && s1 root arity clauses then
      None
    else
      let offEdge =
        flatMap
          (m => dispMemberNonTailExprs cf isFn fa bindIx memberSet m)
          members
      let helpers = flatMap (allCallHeads cf) offEdge
      -- A member's own reference to another member off a sanctioned edge, checked
      -- last, has no definition to call, since no entry records it.
      if reachesMember graph memberSet helpers then
        None
      else if anyList
        (h => omHasKey h memberSet)
        (flatMap (dictHeads cf) offEdge) then
        None
      else
        let entries = dispEntries root memberSet headsMap implHeads members
        Some (DispGroup root members entries)

-- The non-root members referenced by a bind or impl body outside the group. A
-- group of the root alone has none, and must not pay for the walk over every
-- bind's heads.
dispEntries : String ->
  OrdMap Unit ->
  List (String, List String) ->
  List String ->
  List String ->
  List String
dispEntries root memberSet headsMap implHeads members =
  let innerSet = omDelete root memberSet
  if omSize innerSet == 0 then
    []
  else
    let outside =
      omFromNames
        (filterList (h => omHasKey h innerSet) implHeads
          ++ flatMap (p => dispEntryRefs memberSet innerSet p) headsMap)
        omEmpty
    filterList (m => omHasKey m outside) members

-- the non-root members a bind OUTSIDE the group references.
dispEntryRefs : OrdMap Unit ->
  OrdMap Unit ->
  (String, List String) ->
  List String
dispEntryRefs memberSet innerSet (name, heads) =
  if omHasKey name memberSet then
    []
  else
    filterList (h => omHasKey h innerSet) heads

-- The binds each bind refers to, and the binds in callee order: a bind's rank is at
-- least that of every bind it reaches, and the binds of one cycle share a rank.
data HelperGraph = HelperGraph {
  callees : OrdMap (List String),
  ranks : OrdMap Int,
}

helperGraph : List (String, List String) -> HelperGraph
helperGraph varHeads =
  let names = map fst varHeads
  let known = omFromNames names omEmpty
  -- `reverseL` so the first entry wins on a duplicate name
  let callees =
    omFromPairs
      (reverseL
        (map
          (p => (fst p, filterList (h => omHasKey h known) (snd p)))
          varHeads))
      omEmpty
  HelperGraph {
    callees = callees,
    ranks = rankComponents 0 (tarjanSCCs names callees) omEmpty,
  }

rankComponents : Int -> List (List String) -> OrdMap Int -> OrdMap Int
rankComponents _ [] ranks = ranks
rankComponents i (names :: rest) ranks =
  rankComponents
    (i + 1)
    rest
    (fold (acc name => omInsert name i acc) ranks names)

-- Whether a bind of [starts] reaches one of [members].  A bind ranked below every
-- member reaches none, so the walk stays among the binds between the members and
-- their helpers, and no edit outside that band changes its answer or its cost.
reachesMember : HelperGraph -> OrdMap Unit -> List String -> Bool
reachesMember graph members starts =
  match filterMap (m => omLookup m graph.ranks) (omKeys members)
    [] => False
    r :: rest => reachesAbove graph (fold min r rest) members starts

reachesAbove : HelperGraph -> Int -> OrdMap Unit -> List String -> Bool
reachesAbove graph lowest members starts = go starts omEmpty
  where
    go [] _ = False
    go (h :: rest) visited =
      if omHasKey h members then
        True
      else if omHasKey h visited
        || optionOr (0 - 1) (omLookup h graph.ranks) < lowest then
        go rest visited
      else
        go
          (optionOr [] (omLookup h graph.callees) ++ rest)
          (omInsert h () visited)

-- peel a chain of conses `h1 :: h2 :: … :: bottom` → (heads, bottom).
export
dispPeelCons : CExpr -> (List CExpr, CExpr)
dispPeelCons (CBinPrim "::" h t _ _) =
  let (hs, b) = dispPeelCons t
  (h :: hs, b)
dispPeelCons e = ([], e)

-- The function an application's head names, canonicalized by [cf], with the
-- dictionary routes and the arguments it passes.  A constrained function occurs as a
-- `CDict` whose routes fill its leading `$dict` parameters, which its lowered arity
-- counts.
export
dispCallee : (String -> String) ->
  CExpr ->
  Option (String, List Route, List CExpr)
dispCallee cf e = match flattenApp e []
  (CVar f _, args) => Some (cf f, [], args)
  (CDict f routes, args) => Some (cf f, routes, args)
  _ => None

-- whether a call passing [routes] and [args] supplies exactly [arity] words
export
dispSaturates : Int -> List Route -> List CExpr -> Bool
dispSaturates arity routes args = listLen routes + listLen args == arity

-- a spine-cons leaf `<h1> :: … :: f <saturated>` where `ok f` holds: Some (peeled
-- heads, bottom callee, its dictionary routes, its args); None if the leaf is not
-- that shape.  This ONE
-- classifier is shared by detection, validation, and the leaf emit, so the three
-- agree exactly on what is (and is not) a spine cons.
export
dispSpineParts : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  (String -> Bool) ->
  CExpr ->
  Option (List CExpr, String, List Route, List CExpr)
dispSpineParts cf isFn fa ok e = match dispPeelCons e
  ([], _) => None
  (heads, bottom) => do
    (f, routes, args) <- dispCallee cf bottom
    if ok f && isFn f && dispSaturates (fa f) routes args then
      Some (heads, f, routes, args)
    else
      None

-- pass 0: the bottom-target names of every peeled tail-position spine cons.
dispBindConsTargets : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  CBind ->
  List String
dispBindConsTargets cf isFn fa fnSet (CBind _ clauses _ _) =
  flatMap (c => dispExprConsTargets cf isFn fa fnSet (clauseBodyOf c)) clauses

dispExprConsTargets : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  CExpr ->
  List String
dispExprConsTargets cf isFn fa fnSet other0 = go other0
  where
    go (CIf _ t f) = go t ++ go f
    go (CLet _ _ _ b) = go b
    go (CBlock stmts) = match lastStmtExpr stmts
      Some ex => go ex
      None => []
    go (CDecision _ arms _) = flatMap (a => go (armBody a)) arms
    go other = match dispSpineParts cf isFn fa (f => omHasKey f fnSet) other
      Some (_, f, _, _) => [f]
      None => []

-- does `e` mention `root` as a call head anywhere (keeps cons HEADS
-- root-free so the cell's lead fields don't themselves re-enter the spine)?
export
dispCallsRoot : (String -> String) -> String -> CExpr -> Bool
dispCallsRoot cf root e = contains root (allCallHeads cf e)

export
allCallHeads : (String -> String) -> CExpr -> List String
allCallHeads cf (CVar f _) = [cf f]
allCallHeads cf (CApp f args _) =
  allCallHeads cf f ++ flatMap (allCallHeads cf) args
allCallHeads cf (CLam _ b) = allCallHeads cf b
allCallHeads cf (CLet _ _ e1 e2) = allCallHeads cf e1 ++ allCallHeads cf e2
allCallHeads cf (CLetGroup binds b) =
  flatMap (bd => dispBindHeads cf bd) binds ++ allCallHeads cf b
allCallHeads cf (CBlock stmts) = flatMap (allCallHeadsStmt cf) stmts
allCallHeads cf (CIf c t f) =
  allCallHeads cf c ++ allCallHeads cf t ++ allCallHeads cf f
allCallHeads cf (CBinPrim _ l r _ _) = allCallHeads cf l ++ allCallHeads cf r
allCallHeads cf (CUnOp _ x _ _) = allCallHeads cf x
allCallHeads cf (CMatch s arms) =
  allCallHeads cf s ++ flatMap (allArmHeads cf) arms
allCallHeads cf (CDecision s arms _) =
  allCallHeads cf s ++ flatMap (allArmHeads cf) arms
allCallHeads cf (CTuple es) = flatMap (allCallHeads cf) es
allCallHeads cf (CList es) = flatMap (allCallHeads cf) es
allCallHeads cf (CArray es) = flatMap (allCallHeads cf) es
allCallHeads cf (CRecord _ fs) =
  flatMap (f => allCallHeads cf (dispFieldExpr f)) fs
allCallHeads cf (CFieldAccess x _ _ _) = allCallHeads cf x
allCallHeads cf (CRecordUpdate _ base fs) =
  allCallHeads cf base ++ flatMap (f => allCallHeads cf (dispFieldExpr f)) fs
allCallHeads cf (CVariantUpdate _ base fs) =
  allCallHeads cf base ++ flatMap (f => allCallHeads cf (dispFieldExpr f)) fs
allCallHeads cf (CRangeList lo hi _) = allCallHeads cf lo ++ allCallHeads cf hi
allCallHeads cf (CRangeArray lo hi _) = allCallHeads cf lo ++ allCallHeads cf hi
allCallHeads cf (CStatic e) = allCallHeads cf e
allCallHeads _ (CLit _ | CMethod _ _ | CDict _ _) = []

-- every function [e] references with dictionaries, which `allCallHeads` leaves out.
dictHeads : (String -> String) -> CExpr -> List String
dictHeads cf e =
  foldExpr
    (acc x => match x
      CDict f _ => cf f :: acc
      _ => acc)
    []
    e

dispBindDictHeads : (String -> String) -> CBind -> List String
dispBindDictHeads cf (CBind _ clauses _ _) =
  flatMap (c => dictHeads cf (clauseBodyOf c)) clauses

-- an arm's heads, INCLUDING its guard expressions (a guard runs before the arm
-- body is selected — a group-fn reference there is just as live as one in the body).
allArmHeads : (String -> String) -> CArm -> List String
allArmHeads cf (CArm _ guards body) =
  flatMap (dispGuardHeads cf) guards ++ allCallHeads cf body
allArmHeads cf (CArmAlt _ guards _) = flatMap (dispGuardHeads cf) guards

dispGuardHeads : (String -> String) -> CGuard -> List String
dispGuardHeads cf (CGBool c) = allCallHeads cf c
dispGuardHeads cf (CGBind _ e) = allCallHeads cf e

-- every head referenced anywhere in a bind's clause bodies (pass-0 table for the
-- external-entry + helper-closure checks).
dispBindHeads : (String -> String) -> CBind -> List String
dispBindHeads cf (CBind _ clauses _ _) =
  flatMap (c => allCallHeads cf (clauseBodyOf c)) clauses

-- every head referenced from a lowered impl/default body (impl bodies are outside
-- the CBind list but can still call into a group).
dispImplEntryHeads : (String -> String) -> CImplEntry -> List String
dispImplEntryHeads cf (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ body)) =
  allCallHeads cf body
dispImplEntryHeads cf (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ body)) =
  allCallHeads cf body

allCallHeadsStmt : (String -> String) -> CStmt -> List String
allCallHeadsStmt cf (CSExpr e) = allCallHeads cf e
allCallHeadsStmt cf (CSLet _ _ e) = allCallHeads cf e
allCallHeadsStmt cf (CSAssign _ e) = allCallHeads cf e

dispFieldExpr : CField -> CExpr
dispFieldExpr (CField _ _ e) = e

-- grow the group.  The worklist is a two-list FIFO queue (front/back, back held
-- reversed) and the accepted-member list is built by PREPEND (`accRev`, reversed once
-- at the end) with `accSet` as its membership index — #1029.  All three replace the
-- old `rest ++ toAdd` / `acc ++ toAdd` / `contains n acc` trio, which made every
-- worklist step O(members) in BOTH comparisons and allocation.  The emitted member
-- SEQUENCE is unchanged: the queue is FIFO, and `dispAddNew` keeps first-occurrence
-- order exactly as `dedup (filterList …)` did.
-- For each member, every tail leaf must be (1) base, (2) a peeled spine cons bottoming
-- in a saturated group-fn call, or (3) a saturated tail-call to a group fn (NEW group
-- members are enqueued).  Any other tail leaf shape ⇒ reject (None).  Termination is via the
-- worklist (finite # fns).
-- `parents` records, per added member, WHICH member pulled it in (the BFS tree); it
-- exists only so a v7 bail can mark the whole discovery path doomed.  Returns the
-- member list and the (possibly extended) `doomed` set.
dispGrow : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap CBind ->
  OrdMap Unit ->
  OrdMap Unit ->
  String ->
  List String ->
  List String ->
  List String ->
  OrdMap Unit ->
  OrdMap String ->
  OrdMap Unit ->
  (Option (List String), OrdMap Unit)
-- Bound: a where-local go would take 13 parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
dispGrow _ _ _ _ _ _ _ [] [] accRev _ _ doomed =
  (Some (reverseL accRev), doomed)
dispGrow cf isFn fa bindIx fnSet claimed root [] back accRev accSet parents doomed =
  dispGrow
    cf
    isFn
    fa
    bindIx
    fnSet
    claimed
    root
    (reverseL back)
    []
    accRev
    accSet
    parents
    doomed
dispGrow cf isFn fa bindIx fnSet claimed root (m :: rest) back accRev accSet parents doomed =
  match omLookup m bindIx
    None => (None, doomed)
    Some (CBind _ clauses _ _) =>
      -- A member binds its dictionaries positionally, ahead of its values, so every
      -- clause must bind the same number.  It MAY have literal- or ctor-pattern
      -- clauses (singleOp dispatch on a Char, layout dispatch on the RawTok
      -- head) — the clause-chain emit handles them and the context redirect
      -- reaches each arm's leaves.
      if not (dictUniformClauses clauses) then
        (None, doomed)
      else match dispMemberTailsOk cf isFn fa fnSet root clauses
        None => (None, doomed)
        Some newMembers =>
          match dispAddNew newMembers claimed doomed m accRev accSet parents []
            None => (None, dispMarkDoomed parents m doomed)
            Some (accRev2, accSet2, parents2, addedRev) =>
              dispGrow
                cf
                isFn
                fa
                bindIx
                fnSet
                claimed
                root
                rest
                (addedRev ++ back)
                accRev2
                accSet2
                parents2
                doomed

-- Fold the newly-referenced members into (accRev, accSet, parents), returning also the
-- additions in REVERSE order (ready to splice onto the queue's reversed back).
-- Drops names already accepted — first-occurrence-wins, matching the `dedup
-- (filterList …)` it replaces.
--
-- ⚠️ The `claimed`/`doomed` bail is NOT an extra rejection rule: `dispValidate`'s FIRST
-- check is `anyList (m => omHasKey m claimed) members ⇒ None`, so a group that reaches a
-- claimed fn was ALREADY rejected.  Deciding it here instead of after growing the whole
-- family is what removes the outer factor of the near-cubic (#1029): a long chain of
-- candidate roots would otherwise re-grow the entire remaining family once per root only to
-- have `dispValidate` throw it away on v7.
dispAddNew : List String ->
  OrdMap Unit ->
  OrdMap Unit ->
  String ->
  List String ->
  OrdMap Unit ->
  OrdMap String ->
  List String ->
  Option (List String, OrdMap Unit, OrdMap String, List String)
-- Bound: a where-local go would take 8 parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
dispAddNew [] _ _ _ accRev accSet parents addedRev =
  Some (accRev, accSet, parents, addedRev)
dispAddNew (n :: rest) claimed doomed m accRev accSet parents addedRev =
  if omHasKey n accSet then
    dispAddNew rest claimed doomed m accRev accSet parents addedRev
  else if omHasKey n claimed || omHasKey n doomed then
    None
  else
    dispAddNew
      rest
      claimed
      doomed
      m
      (n :: accRev)
      (omInsert n () accSet)
      (omInsert n m parents)
      (n :: addedRev)

-- WHY THIS IS SOUND, and it is the one inference in this file worth re-deriving before
-- you touch it.  `m` was being scanned when a tail-referenced name turned out to be
-- claimed-or-doomed.  Two facts make the conclusion "no group containing `m` can ever
-- validate" exact rather than a heuristic:
--   (1) `dispMemberTailsOk`'s RETURNED member list is root-independent — the root only
--       ever decides Some-vs-None (dispLeafOk consults it solely through dispCallsRoot /
--       dispLeafIsBase).  So for ANY group G with m ∈ G, growing G either fails outright
--       or must pull in exactly the same names, and therefore reaches the same
--       claimed-or-doomed fn — where v7 rejects it.  Either way: None.
--   (2) `claimed` only ever GROWS, so a verdict recorded here can never be invalidated
--       by a group accepted later.
-- The same argument lifts to every ANCESTOR on the discovery path (each pulled the next
-- one in), which is why `parents` is walked.  It does NOT lift to siblings — a member on
-- a different branch need not reach the claimed fn — so ONLY the path is marked.
-- Under-marking is free (it costs a re-walk, never a wrong answer); over-marking would
-- silently drop a real group, so keep this exact.
--
-- The `already doomed` short-circuit is deliberate: it bounds the walk, and stopping
-- early can only under-mark.
dispMarkDoomed : OrdMap String -> String -> OrdMap Unit -> OrdMap Unit
dispMarkDoomed parents m doomed =
  if omHasKey m doomed then
    doomed
  else
    let d2 = omInsert m () doomed
    match omLookup m parents
      Some p => dispMarkDoomed parents p d2
      None => d2

-- check every clause's every tail leaf; collect the NEW group fns referenced by case-(2)
-- cons bottoms and case-(3) tail-calls.  Returns None if any leaf is an unsupported shape.
dispMemberTailsOk : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  String ->
  List CClause ->
  Option (List String)
dispMemberTailsOk cf isFn fa fnSet root clauses =
  dispClausesGo cf isFn fa fnSet root clauses []

dispClausesGo : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  String ->
  List CClause ->
  List String ->
  Option (List String)
dispClausesGo cf isFn fa fnSet root xs0 found0 = go xs0 found0
  where
    go [] found = Some found
    go ((CClause _ body) :: rest) found =
      match dispLeavesOk cf isFn fa fnSet root body found
        None => None
        Some found2 => go rest found2

-- descend the tail wrappers; check each leaf; accumulate referenced new group fns.
-- (Block-prefix statements, let-RHSs, guards, and scrutinees are validated by
-- dispValidate's v3 non-tail-heads walk against the FINAL member set.)
dispLeavesOk : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  String ->
  CExpr ->
  List String ->
  Option (List String)
dispLeavesOk cf isFn fa fnSet root other0 found0 = go other0 found0
  where
    go (CIf _ t f) found = match go t found
      None => None
      Some f2 => go f f2
    go (CLet False (PVar _ _ _) _ b) found = go b found
    go (CLet False PWild _ b) found = go b found
    go (CBlock stmts) found = match lastStmtExpr stmts
      Some ex => go ex found
      None => None
    go (CDecision _ arms _) found = dispArmsOk cf isFn fa fnSet root arms found
    go other found = dispLeafOk cf isFn fa fnSet root other found

dispArmsOk : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  String ->
  List CArm ->
  List String ->
  Option (List String)
dispArmsOk cf isFn fa fnSet root xs0 found0 = go xs0 found0
  where
    go [] found = Some found
    go ((CArm _ guards body) :: rest) found =
      -- only ordinary bool guards (the same restriction the tail emit honors); a refutable
      -- guard binder would complicate the leaf rewrite — reject the group.
      if not (allBoolGuards guards) then
        None
      else match dispLeavesOk cf isFn fa fnSet root body found
        None => None
        Some f2 => go rest f2
    go ((CArmAlt _ guards _) :: rest) found =
      if allBoolGuards guards then go rest found else None

-- classify a single LEAF.  peeled spine cons bottoming in a saturated user-fn call
-- ⇒ ok + the bottom fn joins the group.  bare saturated tail-call to a user fn ⇒ ok
-- + it joins.  base (no reference to root) ⇒ ok.  Anything else ⇒ None.
dispLeafOk : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  String ->
  CExpr ->
  List String ->
  Option (List String)
dispLeafOk cf isFn fa fnSet root e found =
  match dispSpineParts cf isFn fa (f => omHasKey f fnSet) e
    Some (heads, f, _, _) =>
      -- the heads become the cells' lead fields; one that re-enters the root would
      -- run a nested spine build mid-leaf — poison the group.  (Non-root member
      -- references in heads are caught by dispValidate v3.)
      if anyListM (h => dispCallsRoot cf root h) heads then
        None
      else
        Some (f :: found)
    None => match dispCallee cf e
      Some (f, routes, args) =>
        if omHasKey f fnSet && isFn f && dispSaturates (fa f) routes args then
          -- saturated tail-call to a user fn (the root included): pull it into the
          -- group (case 3).  Its own tails are validated when the worklist reaches it.
          Some (f :: found)
        else if dispLeafIsBase cf root e then
          Some found
        else
          None
      None => if dispLeafIsBase cf root e then Some found else None

-- a BASE leaf: a value with NO call to `root` and no tail-call into a group fn — e.g. `[]`,
-- a literal, a non-recursive value.  (Root-free here; dispValidate v3 re-checks every
-- base against the FULL member set.)
dispLeafIsBase : (String -> String) -> String -> CExpr -> Bool
dispLeafIsBase cf root e = not (dispCallsRoot cf root e)

-- the group built a Cons spine somewhere (sanity: the dest carries Cons cells).
dispGroupHasSpineCons : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap CBind ->
  OrdMap Unit ->
  List String ->
  Bool
dispGroupHasSpineCons cf isFn fa bindIx memberSet members =
  anyListM (m => dispMemberHasSpineCons cf isFn fa bindIx memberSet m) members

dispMemberHasSpineCons : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap CBind ->
  OrdMap Unit ->
  String ->
  Bool
dispMemberHasSpineCons cf isFn fa bindIx memberSet m = match omLookup m bindIx
  Some (CBind _ cs _ _) =>
    anyListM
      (c =>
        isNonEmptyL (dispExprConsTargets cf isFn fa memberSet (clauseBodyOf c)))
      cs
  None => False

-- v3 walk: every expression in a member body that is NOT on a sanctioned tail edge
-- (the bare tail callee / the spine-cons bottom callee).  Mirrors dispLeavesOk's
-- structural descent EXACTLY, so detection, validation, and emit classify each leaf
-- identically.  Collected: if-conds, let-RHSs, block prefixes, scrutinees, guards,
-- cons heads, sanctioned-call args, and whole base exprs.
dispMemberNonTailExprs : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap CBind ->
  OrdMap Unit ->
  String ->
  List CExpr
dispMemberNonTailExprs cf isFn fa bindIx memberSet m = match omLookup m bindIx
  Some (CBind _ clauses _ _) =>
    flatMap
      (c => dispNonTailExprs cf isFn fa memberSet (clauseBodyOf c))
      clauses
  None => []

dispNonTailExprs : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  CExpr ->
  List CExpr
dispNonTailExprs cf isFn fa memberSet leaf0 = go leaf0
  where
    go (CIf c t f) = c :: go t ++ go f
    go (CLet False (PVar _ _ _) rhs b) = rhs :: go b
    go (CLet False PWild rhs b) = rhs :: go b
    go (CBlock stmts) = dispStmtNonTailExprs cf isFn fa memberSet stmts
    go (CDecision scrut arms _) =
      scrut :: flatMap (a => dispArmNonTailExprs cf isFn fa memberSet a) arms
    go leaf = match dispSpineParts cf isFn fa (f => omHasKey f memberSet) leaf
      Some (heads, _, _, args) => heads ++ args
      None => match dispCallee cf leaf
        Some (f, routes, args) =>
          if omHasKey f memberSet && dispSaturates (fa f) routes args then
            args
          else
            [leaf]
        None => [leaf]

dispArmNonTailExprs : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  CArm ->
  List CExpr
dispArmNonTailExprs cf isFn fa memberSet (CArm _ guards body) =
  map dispGuardExpr guards ++ dispNonTailExprs cf isFn fa memberSet body
dispArmNonTailExprs _ _ _ _ (CArmAlt _ guards _) = map dispGuardExpr guards

dispGuardExpr : CGuard -> CExpr
dispGuardExpr (CGBool c) = c
dispGuardExpr (CGBind _ e) = e

dispStmtNonTailExprs : (String -> String) ->
  (String -> Bool) ->
  (String -> Int) ->
  OrdMap Unit ->
  List CStmt ->
  List CExpr
dispStmtNonTailExprs cf isFn fa memberSet xs0 = go xs0
  where
    go [CSExpr ex] = dispNonTailExprs cf isFn fa memberSet ex
    go (s :: rest) = stmtExpr s :: go rest
    go [] = []

-- effectful anyList: the spine-cons / call-head walks thread effectful
-- hooks, so a short-circuiting any over an effectful predicate is needed.
anyListM : (a -> Bool) -> List a -> Bool
anyListM _ [] = False
anyListM p (x :: rest) =
  let h = p x
  if h then True else anyListM p rest

-- The self-recursive TRMC verdict.  `eligibleFns` holds every top-level function, and
-- `eligibleImpls` every impl group (one `(method, key)` pair, its clauses in program
-- order), whose clauses `trmcEligible` accepts with a uniform count of leading
-- dictionary parameters.
--
-- The verdict is the same on both backends, and each realizes every eligible
-- function as a destination-passing loop.  What differs is only the cell a
-- constructor leaf links.  LLVM allocates every leaf through its constructor
-- tag.  Wasm picks the struct per function: the built-in list cell when the
-- leaves are `::` (`ctorTailIsCons`), the user constructor's struct otherwise.
-- A dispatch-group member is emitted by its group, not by this verdict.
--
-- A constructor is a name in the program's constructor table.  Wasm's own table
-- also answers for reserved and synthetic names the program may not declare
-- (`Some`, `Ok`, `Err`, `Cons`, `Tup<n>`).  None of them can head a leaf whose
-- last field is the self-call: `Some (f x)` returned by `f` would need
-- `Option T = T`, and the list and tuple cells lower to `::` and tuple nodes, not
-- applications.  So, for a typechecked program, the one table gives both backends
-- the verdict they computed.  Untyped input (the `wasm_emit_main` probe) can head
-- such a leaf, and there the plan's verdict is the narrower one.
public export data TrmcVerdicts = TrmcVerdicts {
  eligibleFns : OrdMap Unit,
  eligibleImpls : OrdMap Unit,
}

-- does the TRMC verdict hold for top-level function [name]?
export
isTrmcFn : TrmcVerdicts -> String -> Bool
isTrmcFn v name = omHasKey name v.eligibleFns

-- does the TRMC verdict hold for the impl group of [method] at instance [key]?
export
isTrmcImpl : TrmcVerdicts -> String -> String -> Bool
isTrmcImpl v method key = omHasKey (lenKey method ++ key) v.eligibleImpls
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true) (mem "Addr" true) (mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "patBinders" false) (mem "stmtExpr" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "givenNames" false) (mem "instanceWord" false) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true) (mem "CArm" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryBody" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "contains" false) (mem "listLen" false) (mem "filterList" false) (mem "reverseL" false) (mem "anyList" false) (mem "isNonEmptyL" false) (mem "dedup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omDelete" false) (mem "omSize" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DData Public "SelfRef" () ((variant "SelfByVar" (ConPos (TyCon "String"))) (variant "SelfByMethod" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "flattenApp" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "flattenApp" ((PCon "CApp" (PVar "f") (PVar "args") PWild) (PVar "acc")) (EApp (EApp (EVar "flattenApp") (EVar "f")) (EBinOp "++" (EVar "args") (EVar "acc"))))
(DFunDef false "flattenApp" ((PCon "CStatic" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "flattenApp") (EVar "e")) (EVar "acc")))
(DFunDef false "flattenApp" ((PVar "hd") (PVar "acc")) (ETuple (EVar "hd") (EVar "acc")))
(DTypeSig true "lengthS" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "lengthS" ((PList)) (ELit (LInt 0)))
(DFunDef false "lengthS" ((PCons PWild (PVar "xs"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "lengthS") (EVar "xs"))))
(DTypeSig true "freeVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVars" ((PVar "b") (PVar "ex")) (EApp (EApp (EVar "freeVarsIn") (EApp (EApp (EVar "omFromNames") (EVar "b")) (EVar "omEmpty"))) (EVar "ex")))
(DTypeSig false "freeVarsIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsIn" (PWild (PCon "CLit" PWild)) (EListLit))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CVar" (PVar "x") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "b")) (EListLit) (EListLit (EVar "x"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "f")) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeVarsIn") (EVar "b"))) (EVar "args"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CLam" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "freeVarsIn") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "b"))) (EVar "body")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PVar "b2") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (DoLet false false (PVar "fe1") (EIf (EVar "recF") (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "e1")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e1")))) (DoExpr (EBinOp "++" (EVar "fe1") (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "e2"))))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "b2") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "b"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "freeVarsBinds") (EVar "b2")) (EVar "binds")) (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "body"))))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "freeVarsStmts") (EVar "b")) (EVar "stmts")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "c")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "t"))) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "f"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "l")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "r"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "x")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "scrut")) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "arms"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "scrut")) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "arms"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "es")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "es")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "lo")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "hi"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "fields")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "base")) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "updates"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "base")) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "updates"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "es")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "lo")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "hi"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EApp (EApp (EVar "freeGivens") (EVar "b")) (EBinOp "::" (EVar "route") (EBinOp "++" (EVar "implRoutes") (EVar "methRoutes")))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CDict" (PVar "n") (PVar "routes"))) (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "b")) (EListLit) (EListLit (EVar "n"))) (EApp (EApp (EVar "freeGivens") (EVar "b")) (EVar "routes"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e")))
(DTypeSig true "freeGivens" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeGivens" ((PVar "b") (PVar "routes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "b"))))) (EApp (EApp (EVar "flatMap") (EVar "givenNames")) (EVar "routes"))))
(DTypeSig true "freeVarsFields" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsFields" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsFields" ((PVar "b") (PCons (PCon "CField" PWild PWild (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsList" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsList" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsList" ((PVar "b") (PCons (PVar "e") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e")) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsArms" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsArms" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsArms" ((PVar "b") (PCons (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "gfree") (PVar "b2")) (EApp (EApp (EVar "freeVarsGuards") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (EVar "guards"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "gfree") (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "body"))) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "rest"))))))
(DFunDef false "freeVarsArms" ((PVar "b") (PCons (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EVar "fst") (EApp (EApp (EVar "freeVarsGuards") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (EVar "guards"))) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "rest"))))
(DTypeSig false "freeVarsGuards" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "freeVarsGuards" ((PVar "b") (PList)) (ETuple (EListLit) (EVar "b")))
(DFunDef false "freeVarsGuards" ((PVar "b") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "fs") (PVar "b2")) (EApp (EApp (EVar "freeVarsGuards") (EVar "b")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "g")) (EVar "fs")) (EVar "b2")))))
(DFunDef false "freeVarsGuards" ((PVar "b") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "fs") (PVar "b2")) (EApp (EApp (EVar "freeVarsGuards") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "p"))) (EVar "b"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e")) (EVar "fs")) (EVar "b2")))))
(DTypeSig true "freeVarsStmts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsStmts" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsStmts" ((PVar "b") (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsStmts") (EVar "b")) (EVar "rest"))))
(DFunDef false "freeVarsStmts" ((PVar "b") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsStmts") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (EVar "rest"))))
(DFunDef false "freeVarsStmts" ((PVar "b") (PCons (PCon "CSAssign" PWild (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsStmts") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsBinds" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsBinds" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsBinds" ((PVar "b") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsClauses") (EVar "b")) (EVar "clauses")) (EApp (EApp (EVar "freeVarsBinds") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsClauses" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsClauses" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsClauses" ((PVar "b") (PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "b"))) (EVar "body")) (EApp (EApp (EVar "freeVarsClauses") (EVar "b")) (EVar "rest"))))
(DTypeSig true "bindNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindNames" ((PVar "bs")) (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "bs")))
(DTypeSig true "bindName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindName" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig true "trmcEligible" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))))))
(DFunDef false "trmcEligible" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "clauses")) (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "trmcClausesOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "clauses")) (EApp (EApp (EApp (EApp (EApp (EVar "trmcAnyCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "clauses"))))
(DTypeSig true "trmcClausesOk" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))))))
(DFunDef false "trmcClausesOk" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PTuple PWild (PVar "body")) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "trmcAnyCons" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))))))
(DFunDef false "trmcAnyCons" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyHasCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "trmcBodyOk" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "trmcBodyOk" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "c")) (EApp (EVar "go") (EVar "t"))) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild (PVar "rhs") (PVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "rhs")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "selfRefersToBinds") (EVar "self")) (EVar "binds"))) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "scrut")) (EApp (EApp (EApp (EApp (EApp (EVar "trmcArmsOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "arms")))) (clause ((PVar "ex")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "ex")) (EVar "True") (EIf (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "ex")) (EVar "True") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "ex"))))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "trmcArmsOk" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))))
(DFunDef false "trmcArmsOk" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "guards")) (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "guards")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "trmcGuardsSelfFree" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool"))))
(DFunDef false "trmcGuardsSelfFree" (PWild (PList)) (EVar "True"))
(DFunDef false "trmcGuardsSelfFree" ((PVar "self") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "rest"))))
(DFunDef false "trmcGuardsSelfFree" ((PVar "self") (PCons (PCon "CGBind" PWild (PVar "c")) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "rest"))))
(DTypeSig true "trmcBodyHasCons" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "trmcBodyHasCons" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "||" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CLetGroup" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "trmcArmsHaveCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "arms"))) (clause ((PVar "ex")) (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "ex"))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "trmcArmsHaveCons" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))))
(DFunDef false "trmcArmsHaveCons" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CArm" PWild PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyHasCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "isCtorTail" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "isCtorTail" (PWild PWild (PVar "self") (PVar "arity") (PCon "CBinPrim" (PLit (LString "::")) (PVar "head") (PVar "tail") PWild PWild)) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "head")) (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "tail"))))
(DFunDef false "isCtorTail" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "ctor") PWild) (PVar "fields")) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "ic") (EVar "ctor")) (EBinOp "==" (EApp (EVar "lengthS") (EVar "fields")) (EApp (EVar "ar") (EVar "ctor")))) (EBinOp ">=" (EApp (EVar "ar") (EVar "ctor")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "ctorTailFieldsOk") (EVar "self")) (EVar "arity")) (EVar "fields")) (EVar "False"))) (arm PWild () (EVar "False"))))
(DTypeSig true "ctorTailFieldsOk" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "ctorTailFieldsOk" ((PVar "self") (PVar "arity") (PVar "fields")) (EMatch (EApp (EVar "splitLastF") (EVar "fields")) (arm (PCon "Some" (PTuple (PVar "lead") (PVar "last"))) () (EBinOp "&&" (EApp (EApp (EVar "allSelfFreeF") (EVar "self")) (EVar "lead")) (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "last")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "allSelfFreeF" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "allSelfFreeF" (PWild (PList)) (EVar "True"))
(DFunDef false "allSelfFreeF" ((PVar "self") (PCons (PVar "x") (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "x")) (EApp (EApp (EVar "allSelfFreeF") (EVar "self")) (EVar "rest"))))
(DTypeSig true "splitLastF" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "splitLastF" ((PList)) (EVar "None"))
(DFunDef false "splitLastF" ((PList (PVar "x"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "x"))))
(DFunDef false "splitLastF" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "lead") (PVar "last"))) (ETuple (EBinOp "::" (EVar "x") (EVar "lead")) (EVar "last")))) (EApp (EVar "splitLastF") (EVar "rest"))))
(DTypeSig true "isSelfSatApp" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isSelfSatApp" ((PVar "self") (PVar "arity") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "isSelfHead") (EVar "self")) (EApp (EApp (EVar "CDict") (EVar "f")) (EVar "routes"))) (EApp (EVar "dictRoutesForwarded") (EVar "routes"))) (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "routes"))) (EVar "arity")))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "&&" (EApp (EApp (EVar "isSelfHead") (EVar "self")) (EVar "hd")) (EBinOp "||" (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EVar "arity")) (EApp (EApp (EApp (EApp (EVar "receiverSaturated") (EVar "self")) (EVar "arity")) (EVar "hd")) (EVar "args")))))))
(DTypeSig false "receiverSaturated" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "receiverSaturated" ((PCon "SelfByMethod" PWild PWild (PVar "n")) (PVar "arity") (PVar "hd") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "receiverDictCount") (EVar "hd")) (EVar "n"))) (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "args")) (EVar "n")) (EVar "arity"))))
(DFunDef false "receiverSaturated" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "receiverDictCount" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "receiverDictCount" ((PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild PWild (PVar "sups")) (PVar "implRoutes") (PVar "methRoutes")))) (EIf (EBinOp "&&" (EApp (EVar "dictRoutesForwarded") (EVar "methRoutes")) (EApp (EApp (EApp (EVar "ownFields") (EBinOp "++" (EVar "sups") (EVar "implRoutes"))) (ELit (LInt 0))) (ELit (LString "")))) (EBinOp "+" (EApp (EVar "listLen") (EVar "methRoutes")) (ELit (LInt 1))) (ELit (LInt 0))))
(DFunDef false "receiverDictCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "ownFields" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "ownFields" ((PList) PWild PWild) (EVar "True"))
(DFunDef false "ownFields" ((PCons (PCon "RProj" (PCon "RDict" (PVar "r")) (PList (PVar "i"))) (PVar "rest")) (PVar "from") (PVar "recv")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "from")) (EBinOp "||" (EBinOp "==" (EVar "recv") (ELit (LString ""))) (EBinOp "==" (EVar "r") (EVar "recv")))) (EApp (EApp (EApp (EVar "ownFields") (EVar "rest")) (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EVar "r"))))
(DFunDef false "ownFields" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "isSelfHead" (TyFun (TyCon "SelfRef") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isSelfHead" ((PCon "SelfByVar" (PVar "self")) (PCon "CVar" (PVar "f") PWild)) (EBinOp "==" (EVar "f") (EVar "self")))
(DFunDef false "isSelfHead" ((PCon "SelfByVar" (PVar "self")) (PCon "CDict" (PVar "f") PWild)) (EBinOp "==" (EVar "f") (EVar "self")))
(DFunDef false "isSelfHead" ((PCon "SelfByMethod" (PVar "method") (PVar "tag") PWild) (PCon "CMethod" (PVar "m") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "method")) (EBinOp "==" (EApp (EVar "instanceWord") (EVar "route")) (EApp (EVar "Some") (EVar "tag")))))
(DFunDef false "isSelfHead" (PWild PWild) (EVar "False"))
(DTypeSig false "dictRoutesForwarded" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool")))
(DFunDef false "dictRoutesForwarded" ((PList)) (EVar "True"))
(DFunDef false "dictRoutesForwarded" ((PCons (PCon "RDict" PWild) (PVar "rest"))) (EApp (EVar "dictRoutesForwarded") (EVar "rest")))
(DFunDef false "dictRoutesForwarded" ((PCons (PCon "RDictFwd" PWild) (PVar "rest"))) (EApp (EVar "dictRoutesForwarded") (EVar "rest")))
(DFunDef false "dictRoutesForwarded" (PWild) (EVar "False"))
(DTypeSig true "selfFree" (TyFun (TyCon "SelfRef") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "selfFree" ((PCon "SelfByVar" (PVar "self")) (PVar "ex")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "self")) (EApp (EApp (EVar "freeVars") (EListLit)) (EVar "ex")))) (EApp (EVar "not") (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))))
(DFunDef false "selfFree" ((PCon "SelfByMethod" (PVar "method") (PVar "tag") PWild) (PVar "ex")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex"))))
(DTypeSig true "mentionsSelfMethod" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethod" ((PVar "method") (PVar "tag") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "CMethod" (PVar "m") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "method")) (EBinOp "==" (EApp (EVar "instanceWord") (EVar "route")) (EApp (EVar "Some") (EVar "tag"))))) (clause ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "f")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag"))) (EVar "args")))) (clause ((PCon "CLam" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CLet" PWild PWild (PVar "rhs") (PVar "b"))) (EBinOp "||" (EApp (EVar "go") (EVar "rhs")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodBinds") (EVar "method")) (EVar "tag")) (EVar "binds")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodStmts") (EVar "method")) (EVar "tag")) (EVar "stmts"))) (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "go") (EVar "c")) (EApp (EVar "go") (EVar "t"))) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "l")) (EApp (EVar "go") (EVar "r")))) (clause ((PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EVar "go") (EVar "x"))) (clause ((PCon "CMatch" (PVar "s") (PVar "arms"))) (EBinOp "||" (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EVar "mentionsSelfMethodArms") (EVar "method")) (EVar "tag")) (EVar "arms")))) (clause ((PCon "CDecision" (PVar "s") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EVar "mentionsSelfMethodArms") (EVar "method")) (EVar "tag")) (EVar "arms")))) (clause ((PCon "CTuple" (PVar "xs"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodList") (EVar "method")) (EVar "tag")) (EVar "xs"))) (clause ((PCon "CList" (PVar "xs"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodList") (EVar "method")) (EVar "tag")) (EVar "xs"))) (clause ((PCon "CArray" (PVar "xs"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodList") (EVar "method")) (EVar "tag")) (EVar "xs"))) (clause ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "lo")) (EApp (EVar "go") (EVar "hi")))) (clause ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "lo")) (EApp (EVar "go") (EVar "hi")))) (clause ((PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodFields") (EVar "method")) (EVar "tag")) (EVar "fields"))) (clause ((PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EVar "go") (EVar "ex"))) (clause ((PCon "CRecordUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EVar "go") (EVar "base")) (EApp (EApp (EApp (EVar "mentionsSelfMethodFields") (EVar "method")) (EVar "tag")) (EVar "ups")))) (clause ((PCon "CVariantUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EVar "go") (EVar "base")) (EApp (EApp (EApp (EVar "mentionsSelfMethodFields") (EVar "method")) (EVar "tag")) (EVar "ups")))) (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig true "mentionsSelfMethodList" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodList" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "x") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "x")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodArms" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodArms" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodGuards") (EVar "method")) (EVar "tag")) (EVar "guards")) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodGuards") (EVar "method")) (EVar "tag")) (EVar "guards")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodGuards" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodGuards" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "c")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CGBind" PWild (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "c")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodFields" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodFields" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CField" PWild PWild (PVar "v")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "v")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodStmts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodStmts" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "s") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodStmt") (EVar "method")) (EVar "tag")) (EVar "s")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodStmt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CStmt") (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodStmt" ((PVar "method") (PVar "tag") (PCon "CSExpr" (PVar "ex"))) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex")))
(DFunDef false "mentionsSelfMethodStmt" ((PVar "method") (PVar "tag") (PCon "CSLet" PWild PWild (PVar "ex"))) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex")))
(DFunDef false "mentionsSelfMethodStmt" ((PVar "method") (PVar "tag") (PCon "CSAssign" PWild (PVar "ex"))) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex")))
(DTypeSig true "mentionsSelfMethodBinds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodBinds" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodClauses") (EVar "method")) (EVar "tag")) (EVar "clauses")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodClauses" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodClauses" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfDict" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CDict" (PVar "f") PWild)) (EBinOp "==" (EVar "f") (EVar "self")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "f")) (EApp (EApp (EVar "anyList") (EApp (EVar "mentionsSelfDict") (EVar "self"))) (EVar "args"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "b")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CLet" PWild PWild (PVar "rhs") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "rhs")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "b"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictBinds") (EVar "self")) (EVar "binds")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "b"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "mentionsSelfDictStmts") (EVar "self")) (EVar "stmts")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "t"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "f"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "l")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "r"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "x")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CMatch" (PVar "s") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "s")) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "arms"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CDecision" (PVar "s") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "s")) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "arms"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CTuple" (PVar "xs"))) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "xs")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CList" (PVar "xs"))) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "xs")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CArray" (PVar "xs"))) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "xs")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "lo")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "hi"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "lo")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "hi"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "fields")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "base")) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "ups"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "base")) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "ups"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "e")))
(DFunDef false "mentionsSelfDict" (PWild (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CMethod" PWild PWild))) (EVar "False"))
(DTypeSig false "mentionsSelfDictList" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictList" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictList" ((PVar "self") (PCons (PVar "x") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "x")) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictArms" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictArms" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictArms" ((PVar "self") (PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "guards")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "body"))) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "rest"))))
(DFunDef false "mentionsSelfDictArms" ((PVar "self") (PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "guards")) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictGuards" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictGuards" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictGuards" ((PVar "self") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "rest"))))
(DFunDef false "mentionsSelfDictGuards" ((PVar "self") (PCons (PCon "CGBind" PWild (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictFields" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictFields" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictFields" ((PVar "self") (PCons (PCon "CField" PWild PWild (PVar "v")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "v")) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictStmts" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictStmts" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictStmts" ((PVar "self") (PCons (PVar "s") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictStmt") (EVar "self")) (EVar "s")) (EApp (EApp (EVar "mentionsSelfDictStmts") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictStmt" (TyFun (TyCon "String") (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictStmt" ((PVar "self") (PCon "CSExpr" (PVar "ex"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DFunDef false "mentionsSelfDictStmt" ((PVar "self") (PCon "CSLet" PWild PWild (PVar "ex"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DFunDef false "mentionsSelfDictStmt" ((PVar "self") (PCon "CSAssign" PWild (PVar "ex"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DTypeSig false "mentionsSelfDictBinds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictBinds" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictBinds" ((PVar "self") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictClauses") (EVar "self")) (EVar "clauses")) (EApp (EApp (EVar "mentionsSelfDictBinds") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictClauses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictClauses" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictClauses" ((PVar "self") (PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "body")) (EApp (EApp (EVar "mentionsSelfDictClauses") (EVar "self")) (EVar "rest"))))
(DTypeSig true "dropFirstN" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dropFirstN" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EVar "xs") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dropFirstN" (PWild (PList)) (EListLit))
(DFunDef false "dropFirstN" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "dropFirstN") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig true "selfRefersToBinds" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "selfRefersToBinds" (PWild (PList)) (EVar "False"))
(DFunDef false "selfRefersToBinds" ((PVar "self") (PCons (PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "rhs"))) (EApp (EApp (EVar "selfRefersToBinds") (EVar "self")) (EVar "rest"))))
(DFunDef false "selfRefersToBinds" ((PVar "self") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "selfRefersToBindClauses") (EVar "self")) (EVar "clauses")) (EApp (EApp (EVar "selfRefersToBinds") (EVar "self")) (EVar "rest"))))
(DTypeSig true "selfRefersToBindClauses" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool"))))
(DFunDef false "selfRefersToBindClauses" (PWild (PList)) (EVar "False"))
(DFunDef false "selfRefersToBindClauses" ((PVar "self") (PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "body"))) (EApp (EApp (EVar "selfRefersToBindClauses") (EVar "self")) (EVar "rest"))))
(DTypeSig true "consTailArgs" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "consTailArgs" ((PCon "CBinPrim" (PLit (LString "::")) PWild (PVar "tail") PWild PWild)) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "tail")) (EListLit)) (arm (PTuple PWild (PVar "args")) () (EVar "args"))))
(DFunDef false "consTailArgs" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "fields")) () (EMatch (EApp (EVar "splitLastF") (EVar "fields")) (arm (PCon "Some" (PTuple PWild (PVar "last"))) () (EMatch (EApp (EApp (EVar "flattenApp") (EVar "last")) (EListLit)) (arm (PTuple PWild (PVar "args")) () (EVar "args")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "ctorTailName" (TyFun (TyCon "CExpr") (TyCon "String")))
(DFunDef false "ctorTailName" ((PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (ELit (LString "Cons")))
(DFunDef false "ctorTailName" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "ctor") PWild) PWild) () (EVar "ctor")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "ctorTailIsCons" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "ctorTailIsCons" ((PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "ctorTailIsCons" (PWild) (EVar "False"))
(DTypeSig true "ctorTailLeadFields" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "ctorTailLeadFields" ((PCon "CBinPrim" (PLit (LString "::")) (PVar "head") PWild PWild PWild)) (EListLit (EVar "head")))
(DFunDef false "ctorTailLeadFields" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "fields")) () (EMatch (EApp (EVar "splitLastF") (EVar "fields")) (arm (PCon "Some" (PTuple (PVar "lead") PWild)) () (EVar "lead")) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "ctorTailSelfIdx" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "ctorTailSelfIdx" ((PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (ELit (LInt 1)))
(DFunDef false "ctorTailSelfIdx" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "fields")) () (EBinOp "-" (EApp (EVar "lengthS") (EVar "fields")) (ELit (LInt 1))))))
(DData Public "DispGroup" () ((variant "DispGroup" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "dispRootOf" (TyFun (TyCon "DispGroup") (TyCon "String")))
(DFunDef false "dispRootOf" ((PCon "DispGroup" (PVar "root") PWild PWild)) (EVar "root"))
(DTypeSig true "dispMembersOf" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispMembersOf" ((PCon "DispGroup" PWild (PVar "members") PWild)) (EVar "members"))
(DTypeSig true "dispEntriesOf" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispEntriesOf" ((PCon "DispGroup" PWild PWild (PVar "entries"))) (EVar "entries"))
(DTypeSig true "dispGroupOf" (TyFun (TyApp (TyCon "List") (TyCon "DispGroup")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DispGroup")))))
(DFunDef false "dispGroupOf" ((PList) PWild) (EVar "None"))
(DFunDef false "dispGroupOf" ((PCons (PAs "grp" (PCon "DispGroup" PWild (PVar "members") PWild)) (PVar "rest")) (PVar "name")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "members")) (EApp (EVar "Some") (EVar "grp")) (EApp (EApp (EVar "dispGroupOf") (EVar "rest")) (EVar "name"))))
(DTypeSig true "clauseArityOf" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "clauseArityOf" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "clauseArityOf" ((PList)) (ELit (LInt 0)))
(DTypeSig true "clauseBodyOf" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBodyOf" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig true "armBody" (TyFun (TyCon "CArm") (TyCon "CExpr")))
(DFunDef false "armBody" ((PCon "CArm" PWild PWild (PVar "body"))) (EVar "body"))
(DFunDef false "armBody" ((PCon "CArmAlt" PWild PWild PWild)) (EApp (EVar "CLit") (EVar "LUnit")))
(DTypeSig true "allBoolGuards" (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool")))
(DFunDef false "allBoolGuards" ((PList)) (EVar "True"))
(DFunDef false "allBoolGuards" ((PCons (PCon "CGBool" PWild) (PVar "rest"))) (EApp (EVar "allBoolGuards") (EVar "rest")))
(DFunDef false "allBoolGuards" (PWild) (EVar "False"))
(DTypeSig true "lastStmtExpr" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "lastStmtExpr" ((PList)) (EVar "None"))
(DFunDef false "lastStmtExpr" ((PList (PCon "CSExpr" (PVar "ex")))) (EApp (EVar "Some") (EVar "ex")))
(DFunDef false "lastStmtExpr" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastStmtExpr") (EVar "rest")))
(DTypeSig true "dictCountUniform" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Bool")))
(DFunDef false "dictCountUniform" ((PList)) (EVar "True"))
(DFunDef false "dictCountUniform" ((PCons (PVar "pats") (PVar "rest"))) (EApp (EApp (EVar "dictCountUniformGo") (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "rest")))
(DTypeSig false "dictCountUniformGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Bool"))))
(DFunDef false "dictCountUniformGo" (PWild (PList)) (EVar "True"))
(DFunDef false "dictCountUniformGo" ((PVar "n") (PCons (PVar "pats") (PVar "rest"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EVar "n")) (EApp (EApp (EVar "dictCountUniformGo") (EVar "n")) (EVar "rest"))))
(DTypeSig true "methodSelf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "SelfRef")))))
(DFunDef false "methodSelf" ((PVar "method") (PVar "key") (PVar "pats")) (EApp (EApp (EApp (EVar "SelfByMethod") (EVar "method")) (EVar "key")) (EApp (EVar "leadingDictParams") (EVar "pats"))))
(DTypeSig true "dictUniformClauses" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "dictUniformClauses" ((PVar "clauses")) (EApp (EVar "dictCountUniform") (EApp (EApp (EVar "map") (EVar "clausePatsOf")) (EVar "clauses"))))
(DTypeSig false "clausePatsOf" (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "clausePatsOf" ((PCon "CClause" (PVar "pats") PWild)) (EVar "pats"))
(DTypeSig true "dictUniformPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))
(DFunDef false "dictUniformPairs" ((PVar "pairs")) (EApp (EVar "dictCountUniform") (EApp (EApp (EVar "map") (EVar "pairPatsOf")) (EVar "pairs"))))
(DTypeSig false "pairPatsOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "pairPatsOf" ((PTuple (PVar "pats") PWild)) (EVar "pats"))
(DTypeSig true "detectDispatchGroups" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "DispGroup"))))))))))
(DFunDef false "detectDispatchGroups" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "binds") (PVar "allBinds") (PVar "impls")) (EBlock (DoLet false false (PVar "fnSet") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (EVar "omEmpty"))) (DoLet false false (PVar "bindIx") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EVar "b")))) (EVar "binds")))) (EVar "omEmpty"))) (DoLet false false (PVar "consTargets") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "dispBindConsTargets") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "b")))) (EVar "binds"))) (EVar "omEmpty"))) (DoLet false false (PVar "varHeads") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EVar "dedup") (EApp (EApp (EVar "dispBindHeads") (EVar "cf")) (EVar "b")))))) (EVar "allBinds"))) (DoLet false false (PVar "headsMap") (EBinOp "++" (EVar "varHeads") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EApp (EVar "dispBindDictHeads") (EVar "cf")) (EVar "b"))))) (EVar "allBinds")))) (DoLet false false (PVar "implHeads") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "dispImplEntryHeads") (EVar "cf")) (EVar "e")))) (EVar "impls")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "dictHeads") (EVar "cf")) (EApp (EVar "entryBody") (EVar "e"))))) (EVar "impls"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispDetectGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EApp (EVar "helperGraph") (EVar "varHeads"))) (EVar "implHeads")) (EVar "consTargets")) (EVar "binds")) (EListLit)) (EVar "omEmpty")) (EVar "omEmpty")))))
(DTypeSig false "dispDetectGo" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "DispGroup")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "DispGroup")))))))))))))))))
(DFunDef false "dispDetectGo" (PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild (PList) (PVar "accepted") PWild PWild) (EApp (EVar "reverseL") (EVar "accepted")))
(DFunDef false "dispDetectGo" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "fnSet") (PVar "bindIx") (PVar "headsMap") (PVar "graph") (PVar "implHeads") (PVar "consTargets") (PCons (PVar "b") (PVar "rest")) (PVar "accepted") (PVar "claimed") (PVar "doomed")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispTryRoot") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "consTargets")) (EVar "claimed")) (EVar "doomed")) (EVar "b")) (arm (PTuple (PCon "Some" (PVar "grp")) (PVar "doomed2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispDetectGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "consTargets")) (EVar "rest")) (EBinOp "::" (EVar "grp") (EVar "accepted"))) (EApp (EApp (EVar "omFromNames") (EApp (EVar "dispMembersOf") (EVar "grp"))) (EVar "claimed"))) (EVar "doomed2"))) (arm (PTuple (PCon "None") (PVar "doomed2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispDetectGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "consTargets")) (EVar "rest")) (EVar "accepted")) (EVar "claimed")) (EVar "doomed2")))))
(DTypeSig false "dispTryRoot" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyTuple (TyApp (TyCon "Option") (TyCon "DispGroup")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))))))))
(DFunDef false "dispTryRoot" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "fnSet") (PVar "bindIx") (PVar "headsMap") (PVar "graph") (PVar "implHeads") (PVar "consTargets") (PVar "claimed") (PVar "doomed") (PCon "CBind" (PVar "root") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EVar "dictUniformClauses") (EVar "clauses"))) (EApp (EApp (EVar "omHasKey") (EVar "root")) (EVar "consTargets"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "root")) (EVar "claimed")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "root")) (EVar "doomed")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGrow") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "fnSet")) (EVar "claimed")) (EVar "root")) (EListLit (EVar "root"))) (EListLit)) (EListLit (EVar "root"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "root")) (ELit LUnit)) (EVar "omEmpty"))) (EVar "omEmpty")) (EVar "doomed")) (arm (PTuple (PCon "Some" (PVar "members")) (PVar "doomed2")) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispValidate") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "claimed")) (EVar "root")) (EVar "arity")) (EVar "clauses")) (EVar "members")) (EVar "doomed2"))) (arm (PTuple (PCon "None") (PVar "doomed2")) () (ETuple (EVar "None") (EVar "doomed2")))) (ETuple (EVar "None") (EVar "doomed"))))))
(DTypeSig false "dispValidate" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "DispGroup"))))))))))))))))
(DFunDef false "dispValidate" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "bindIx") (PVar "headsMap") (PVar "graph") (PVar "implHeads") (PVar "claimed") (PVar "root") (PVar "arity") (PVar "clauses") (PVar "members")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "claimed")))) (EVar "members")) (EVar "None") (EBlock (DoLet false false (PVar "memberSet") (EApp (EApp (EVar "omFromNames") (EVar "members")) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGroupHasSpineCons") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "memberSet")) (EVar "members"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EVar "members") (EListLit (EVar "root"))) (EApp (EApp (EApp (EVar "s1") (EVar "root")) (EVar "arity")) (EVar "clauses"))) (EVar "None") (EBlock (DoLet false false (PVar "offEdge") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispMemberNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "memberSet")) (EVar "m")))) (EVar "members"))) (DoLet false false (PVar "helpers") (EApp (EApp (EVar "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "offEdge"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "reachesMember") (EVar "graph")) (EVar "memberSet")) (EVar "helpers")) (EVar "None") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "memberSet")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "dictHeads") (EVar "cf"))) (EVar "offEdge"))) (EVar "None") (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EApp (EVar "dispEntries") (EVar "root")) (EVar "memberSet")) (EVar "headsMap")) (EVar "implHeads")) (EVar "members"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "DispGroup") (EVar "root")) (EVar "members")) (EVar "entries")))))))))))))))
(DTypeSig false "dispEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "dispEntries" ((PVar "root") (PVar "memberSet") (PVar "headsMap") (PVar "implHeads") (PVar "members")) (EBlock (DoLet false false (PVar "innerSet") (EApp (EApp (EVar "omDelete") (EVar "root")) (EVar "memberSet"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "innerSet")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "outside") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "innerSet")))) (EVar "implHeads")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "dispEntryRefs") (EVar "memberSet")) (EVar "innerSet")) (EVar "p")))) (EVar "headsMap")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "outside")))) (EVar "members"))))))))
(DTypeSig false "dispEntryRefs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispEntryRefs" ((PVar "memberSet") (PVar "innerSet") (PTuple (PVar "name") (PVar "heads"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "memberSet")) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "innerSet")))) (EVar "heads"))))
(DData Private "HelperGraph" () ((variant "HelperGraph" (ConNamed (field "callees" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ranks" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig false "helperGraph" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "HelperGraph")))
(DFunDef false "helperGraph" ((PVar "varHeads")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "varHeads"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoLet false false (PVar "callees") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "known")))) (EApp (EVar "snd") (EVar "p")))))) (EVar "varHeads")))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "HelperGraph" ((fa "callees" (EVar "callees")) (fa "ranks" (EApp (EApp (EApp (EVar "rankComponents") (ELit (LInt 0))) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "callees"))) (EVar "omEmpty"))))))))
(DTypeSig false "rankComponents" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "rankComponents" (PWild (PList) (PVar "ranks")) (EVar "ranks"))
(DFunDef false "rankComponents" ((PVar "i") (PCons (PVar "names") (PVar "rest")) (PVar "ranks")) (EApp (EApp (EApp (EVar "rankComponents") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc")))) (EVar "ranks")) (EVar "names"))))
(DTypeSig false "reachesMember" (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "reachesMember" ((PVar "graph") (PVar "members") (PVar "starts")) (EMatch (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "graph") "ranks")))) (EApp (EVar "omKeys") (EVar "members"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "r") (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "reachesAbove") (EVar "graph")) (EApp (EApp (EApp (EVar "fold") (EVar "min")) (EVar "r")) (EVar "rest"))) (EVar "members")) (EVar "starts")))))
(DTypeSig false "reachesAbove" (TyFun (TyCon "HelperGraph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "reachesAbove" ((PVar "graph") (PVar "lowest") (PVar "members") (PVar "starts")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "False")) (clause ((PCons (PVar "h") (PVar "rest")) (PVar "visited")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "members")) (EVar "True") (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "visited")) (EBinOp "<" (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "graph") "ranks"))) (EVar "lowest"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "visited")) (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "graph") "callees"))) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "h")) (ELit LUnit)) (EVar "visited")))))))) (EApp (EApp (EVar "go") (EVar "starts")) (EVar "omEmpty"))))
(DTypeSig true "dispPeelCons" (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "dispPeelCons" ((PCon "CBinPrim" (PLit (LString "::")) (PVar "h") (PVar "t") PWild PWild)) (EBlock (DoLet false false (PTuple (PVar "hs") (PVar "b")) (EApp (EVar "dispPeelCons") (EVar "t"))) (DoExpr (ETuple (EBinOp "::" (EVar "h") (EVar "hs")) (EVar "b")))))
(DFunDef false "dispPeelCons" ((PVar "e")) (ETuple (EListLit) (EVar "e")))
(DTypeSig true "dispCallee" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "dispCallee" ((PVar "cf") (PVar "e")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "e")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EApp (EVar "Some") (ETuple (EApp (EVar "cf") (EVar "f")) (EListLit) (EVar "args")))) (arm (PTuple (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args")) () (EApp (EVar "Some") (ETuple (EApp (EVar "cf") (EVar "f")) (EVar "routes") (EVar "args")))) (arm PWild () (EVar "None"))))
(DTypeSig true "dispSaturates" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "dispSaturates" ((PVar "arity") (PVar "routes") (PVar "args")) (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args"))) (EVar "arity")))
(DTypeSig true "dispSpineParts" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))))
(DFunDef false "dispSpineParts" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "ok") (PVar "e")) (EMatch (EApp (EVar "dispPeelCons") (EVar "e")) (arm (PTuple (PList) PWild) () (EVar "None")) (arm (PTuple (PVar "heads") (PVar "bottom")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "dispCallee") (EVar "cf")) (EVar "bottom"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "f") (PVar "routes") (PVar "args")) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "ok") (EVar "f")) (EApp (EVar "isFn") (EVar "f"))) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EVar "fa") (EVar "f"))) (EVar "routes")) (EVar "args"))) (EApp (EVar "Some") (ETuple (EVar "heads") (EVar "f") (EVar "routes") (EVar "args"))) (EVar "None")))))))))
(DTypeSig false "dispBindConsTargets" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "dispBindConsTargets" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "dispExprConsTargets") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "dispExprConsTargets" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "dispExprConsTargets" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "other0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "++" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "ex")) () (EApp (EVar "go") (EVar "ex"))) (arm (PCon "None") () (EListLit)))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EVar "go") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))) (clause ((PVar "other")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "dispSpineParts") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnSet")))) (EVar "other")) (arm (PCon "Some" (PTuple PWild (PVar "f") PWild PWild)) () (EListLit (EVar "f"))) (arm (PCon "None") () (EListLit)))))) (EApp (EVar "go") (EVar "other0"))))
(DTypeSig true "dispCallsRoot" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "dispCallsRoot" ((PVar "cf") (PVar "root") (PVar "e")) (EApp (EApp (EVar "contains") (EVar "root")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e"))))
(DTypeSig true "allCallHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CVar" (PVar "f") PWild)) (EListLit (EApp (EVar "cf") (EVar "f"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "f")) (EApp (EApp (EVar "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "args"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "b")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e1")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e2"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "bd")) (EApp (EApp (EVar "dispBindHeads") (EVar "cf")) (EVar "bd")))) (EVar "binds")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "b"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "allCallHeadsStmt") (EVar "cf"))) (EVar "stmts")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "c")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "t"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "f"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "l")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "r"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "x")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CMatch" (PVar "s") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "s")) (EApp (EApp (EVar "flatMap") (EApp (EVar "allArmHeads") (EVar "cf"))) (EVar "arms"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CDecision" (PVar "s") (PVar "arms") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "s")) (EApp (EApp (EVar "flatMap") (EApp (EVar "allArmHeads") (EVar "cf"))) (EVar "arms"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "es")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "es")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "es")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "f")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "dispFieldExpr") (EVar "f"))))) (EVar "fs")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "x")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "base")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "f")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "dispFieldExpr") (EVar "f"))))) (EVar "fs"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "base")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "f")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "dispFieldExpr") (EVar "f"))))) (EVar "fs"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "lo")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "hi"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "lo")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "hi"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DFunDef false "allCallHeads" (PWild (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EListLit))
(DTypeSig false "dictHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dictHeads" ((PVar "cf") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "x")) (EMatch (EVar "x") (arm (PCon "CDict" (PVar "f") PWild) () (EBinOp "::" (EApp (EVar "cf") (EVar "f")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EListLit)) (EVar "e")))
(DTypeSig false "dispBindDictHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispBindDictHeads" ((PVar "cf") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "dictHeads") (EVar "cf")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "allArmHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allArmHeads" ((PVar "cf") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "dispGuardHeads") (EVar "cf"))) (EVar "guards")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "body"))))
(DFunDef false "allArmHeads" ((PVar "cf") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EVar "flatMap") (EApp (EVar "dispGuardHeads") (EVar "cf"))) (EVar "guards")))
(DTypeSig false "dispGuardHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispGuardHeads" ((PVar "cf") (PCon "CGBool" (PVar "c"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "c")))
(DFunDef false "dispGuardHeads" ((PVar "cf") (PCon "CGBind" PWild (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DTypeSig false "dispBindHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispBindHeads" ((PVar "cf") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "dispImplEntryHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispImplEntryHeads" ((PVar "cf") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "body")))
(DFunDef false "dispImplEntryHeads" ((PVar "cf") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "body")))
(DTypeSig false "allCallHeadsStmt" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allCallHeadsStmt" ((PVar "cf") (PCon "CSExpr" (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DFunDef false "allCallHeadsStmt" ((PVar "cf") (PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DFunDef false "allCallHeadsStmt" ((PVar "cf") (PCon "CSAssign" PWild (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DTypeSig false "dispFieldExpr" (TyFun (TyCon "CField") (TyCon "CExpr")))
(DFunDef false "dispFieldExpr" ((PCon "CField" PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "dispGrow" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))))))))
(DFunDef false "dispGrow" (PWild PWild PWild PWild PWild PWild PWild (PList) (PList) (PVar "accRev") PWild PWild (PVar "doomed")) (ETuple (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "accRev"))) (EVar "doomed")))
(DFunDef false "dispGrow" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "fnSet") (PVar "claimed") (PVar "root") (PList) (PVar "back") (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "doomed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGrow") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "fnSet")) (EVar "claimed")) (EVar "root")) (EApp (EVar "reverseL") (EVar "back"))) (EListLit)) (EVar "accRev")) (EVar "accSet")) (EVar "parents")) (EVar "doomed")))
(DFunDef false "dispGrow" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "fnSet") (PVar "claimed") (PVar "root") (PCons (PVar "m") (PVar "rest")) (PVar "back") (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "doomed")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "bindIx")) (arm (PCon "None") () (ETuple (EVar "None") (EVar "doomed"))) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "dictUniformClauses") (EVar "clauses"))) (ETuple (EVar "None") (EVar "doomed")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispMemberTailsOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "clauses")) (arm (PCon "None") () (ETuple (EVar "None") (EVar "doomed"))) (arm (PCon "Some" (PVar "newMembers")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispAddNew") (EVar "newMembers")) (EVar "claimed")) (EVar "doomed")) (EVar "m")) (EVar "accRev")) (EVar "accSet")) (EVar "parents")) (EListLit)) (arm (PCon "None") () (ETuple (EVar "None") (EApp (EApp (EApp (EVar "dispMarkDoomed") (EVar "parents")) (EVar "m")) (EVar "doomed")))) (arm (PCon "Some" (PTuple (PVar "accRev2") (PVar "accSet2") (PVar "parents2") (PVar "addedRev"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGrow") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "fnSet")) (EVar "claimed")) (EVar "root")) (EVar "rest")) (EBinOp "++" (EVar "addedRev") (EVar "back"))) (EVar "accRev2")) (EVar "accSet2")) (EVar "parents2")) (EVar "doomed"))))))))))
(DTypeSig false "dispAddNew" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))))))
(DFunDef false "dispAddNew" ((PList) PWild PWild PWild (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "addedRev")) (EApp (EVar "Some") (ETuple (EVar "accRev") (EVar "accSet") (EVar "parents") (EVar "addedRev"))))
(DFunDef false "dispAddNew" ((PCons (PVar "n") (PVar "rest")) (PVar "claimed") (PVar "doomed") (PVar "m") (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "addedRev")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "accSet")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispAddNew") (EVar "rest")) (EVar "claimed")) (EVar "doomed")) (EVar "m")) (EVar "accRev")) (EVar "accSet")) (EVar "parents")) (EVar "addedRev")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "claimed")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "doomed"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispAddNew") (EVar "rest")) (EVar "claimed")) (EVar "doomed")) (EVar "m")) (EBinOp "::" (EVar "n") (EVar "accRev"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "accSet"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "m")) (EVar "parents"))) (EBinOp "::" (EVar "n") (EVar "addedRev"))))))
(DTypeSig false "dispMarkDoomed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "dispMarkDoomed" ((PVar "parents") (PVar "m") (PVar "doomed")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "doomed")) (EVar "doomed") (EBlock (DoLet false false (PVar "d2") (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (ELit LUnit)) (EVar "doomed"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "parents")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EApp (EVar "dispMarkDoomed") (EVar "parents")) (EVar "p")) (EVar "d2"))) (arm (PCon "None") () (EVar "d2")))))))
(DTypeSig false "dispMemberTailsOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "dispMemberTailsOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "clauses")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispClausesGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "clauses")) (EListLit)))
(DTypeSig false "dispClausesGo" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispClausesGo" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "xs0") (PVar "found0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "found")) (EApp (EVar "Some") (EVar "found"))) (clause ((PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest")) (PVar "found")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispLeavesOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "body")) (EVar "found")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "found2")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "found2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "found0"))))
(DTypeSig false "dispLeavesOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispLeavesOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "other0") (PVar "found0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f")) (PVar "found")) (EMatch (EApp (EApp (EVar "go") (EVar "t")) (EVar "found")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "f2")) () (EApp (EApp (EVar "go") (EVar "f")) (EVar "f2"))))) (clause ((PCon "CLet" (PCon "False") (PCon "PVar" PWild PWild PWild) PWild (PVar "b")) (PVar "found")) (EApp (EApp (EVar "go") (EVar "b")) (EVar "found"))) (clause ((PCon "CLet" (PCon "False") (PCon "PWild") PWild (PVar "b")) (PVar "found")) (EApp (EApp (EVar "go") (EVar "b")) (EVar "found"))) (clause ((PCon "CBlock" (PVar "stmts")) (PVar "found")) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "ex")) () (EApp (EApp (EVar "go") (EVar "ex")) (EVar "found"))) (arm (PCon "None") () (EVar "None")))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild) (PVar "found")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispArmsOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "arms")) (EVar "found"))) (clause ((PVar "other") (PVar "found")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispLeafOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "other")) (EVar "found"))))) (EApp (EApp (EVar "go") (EVar "other0")) (EVar "found0"))))
(DTypeSig false "dispArmsOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispArmsOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "xs0") (PVar "found0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "found")) (EApp (EVar "Some") (EVar "found"))) (clause ((PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest")) (PVar "found")) (EIf (EApp (EVar "not") (EApp (EVar "allBoolGuards") (EVar "guards"))) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispLeavesOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "body")) (EVar "found")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "f2")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "f2")))))) (clause ((PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest")) (PVar "found")) (EIf (EApp (EVar "allBoolGuards") (EVar "guards")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "found")) (EVar "None"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "found0"))))
(DTypeSig false "dispLeafOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispLeafOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "e") (PVar "found")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "dispSpineParts") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnSet")))) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "heads") (PVar "f") PWild PWild)) () (EIf (EApp (EApp (EVar "anyListM") (ELam ((PVar "h")) (EApp (EApp (EApp (EVar "dispCallsRoot") (EVar "cf")) (EVar "root")) (EVar "h")))) (EVar "heads")) (EVar "None") (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "found"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "dispCallee") (EVar "cf")) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnSet")) (EApp (EVar "isFn") (EVar "f"))) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EVar "fa") (EVar "f"))) (EVar "routes")) (EVar "args"))) (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "found"))) (EIf (EApp (EApp (EApp (EVar "dispLeafIsBase") (EVar "cf")) (EVar "root")) (EVar "e")) (EApp (EVar "Some") (EVar "found")) (EVar "None")))) (arm (PCon "None") () (EIf (EApp (EApp (EApp (EVar "dispLeafIsBase") (EVar "cf")) (EVar "root")) (EVar "e")) (EApp (EVar "Some") (EVar "found")) (EVar "None")))))))
(DTypeSig false "dispLeafIsBase" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "dispLeafIsBase" ((PVar "cf") (PVar "root") (PVar "e")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "dispCallsRoot") (EVar "cf")) (EVar "root")) (EVar "e"))))
(DTypeSig false "dispGroupHasSpineCons" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "dispGroupHasSpineCons" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "memberSet") (PVar "members")) (EApp (EApp (EVar "anyListM") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispMemberHasSpineCons") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "memberSet")) (EVar "m")))) (EVar "members")))
(DTypeSig false "dispMemberHasSpineCons" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))))))
(DFunDef false "dispMemberHasSpineCons" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "memberSet") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "bindIx")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "cs") PWild PWild)) () (EApp (EApp (EVar "anyListM") (ELam ((PVar "c")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EApp (EVar "dispExprConsTargets") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EApp (EVar "clauseBodyOf") (EVar "c")))))) (EVar "cs"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "dispMemberNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))))))
(DFunDef false "dispMemberNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "memberSet") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "bindIx")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "dispNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "dispNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "dispNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "memberSet") (PVar "leaf0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "::" (EVar "c") (EBinOp "++" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f"))))) (clause ((PCon "CLet" (PCon "False") (PCon "PVar" PWild PWild PWild) (PVar "rhs") (PVar "b"))) (EBinOp "::" (EVar "rhs") (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CLet" (PCon "False") (PCon "PWild") (PVar "rhs") (PVar "b"))) (EBinOp "::" (EVar "rhs") (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EApp (EVar "dispStmtNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "stmts"))) (clause ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "::" (EVar "scrut") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "dispArmNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "a")))) (EVar "arms")))) (clause ((PVar "leaf")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "dispSpineParts") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "memberSet")))) (EVar "leaf")) (arm (PCon "Some" (PTuple (PVar "heads") PWild PWild (PVar "args"))) () (EBinOp "++" (EVar "heads") (EVar "args"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "dispCallee") (EVar "cf")) (EVar "leaf")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "memberSet")) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EVar "fa") (EVar "f"))) (EVar "routes")) (EVar "args"))) (EVar "args") (EListLit (EVar "leaf")))) (arm (PCon "None") () (EListLit (EVar "leaf"))))))))) (EApp (EVar "go") (EVar "leaf0"))))
(DTypeSig false "dispArmNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "dispArmNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "memberSet") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "dispGuardExpr")) (EVar "guards")) (EApp (EApp (EApp (EApp (EApp (EVar "dispNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "body"))))
(DFunDef false "dispArmNonTailExprs" (PWild PWild PWild PWild (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EVar "map") (EVar "dispGuardExpr")) (EVar "guards")))
(DTypeSig false "dispGuardExpr" (TyFun (TyCon "CGuard") (TyCon "CExpr")))
(DFunDef false "dispGuardExpr" ((PCon "CGBool" (PVar "c"))) (EVar "c"))
(DFunDef false "dispGuardExpr" ((PCon "CGBind" PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "dispStmtNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "dispStmtNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "memberSet") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EApp (EVar "dispNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "ex"))) (clause ((PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EVar "stmtExpr") (EVar "s")) (EApp (EVar "go") (EVar "rest")))) (clause ((PList)) (EListLit)))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "anyListM" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "anyListM" (PWild (PList)) (EVar "False"))
(DFunDef false "anyListM" ((PVar "p") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "p") (EVar "x"))) (DoExpr (EIf (EVar "h") (EVar "True") (EApp (EApp (EVar "anyListM") (EVar "p")) (EVar "rest"))))))
(DData Public "TrmcVerdicts" () ((variant "TrmcVerdicts" (ConNamed (field "eligibleFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "eligibleImpls" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "isTrmcFn" (TyFun (TyCon "TrmcVerdicts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isTrmcFn" ((PVar "v") (PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "v") "eligibleFns")))
(DTypeSig true "isTrmcImpl" (TyFun (TyCon "TrmcVerdicts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isTrmcImpl" ((PVar "v") (PVar "method") (PVar "key")) (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key"))) (EFieldAccess (EVar "v") "eligibleImpls")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true) (mem "Addr" true) (mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "patBinders" false) (mem "stmtExpr" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "givenNames" false) (mem "instanceWord" false) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true) (mem "CArm" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryBody" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "contains" false) (mem "listLen" false) (mem "filterList" false) (mem "reverseL" false) (mem "anyList" false) (mem "isNonEmptyL" false) (mem "dedup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omDelete" false) (mem "omSize" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DData Public "SelfRef" () ((variant "SelfByVar" (ConPos (TyCon "String"))) (variant "SelfByMethod" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "flattenApp" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "flattenApp" ((PCon "CApp" (PVar "f") (PVar "args") PWild) (PVar "acc")) (EApp (EApp (EVar "flattenApp") (EVar "f")) (EBinOp "++" (EVar "args") (EVar "acc"))))
(DFunDef false "flattenApp" ((PCon "CStatic" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "flattenApp") (EVar "e")) (EVar "acc")))
(DFunDef false "flattenApp" ((PVar "hd") (PVar "acc")) (ETuple (EVar "hd") (EVar "acc")))
(DTypeSig true "lengthS" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "lengthS" ((PList)) (ELit (LInt 0)))
(DFunDef false "lengthS" ((PCons PWild (PVar "xs"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "lengthS") (EVar "xs"))))
(DTypeSig true "freeVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVars" ((PVar "b") (PVar "ex")) (EApp (EApp (EVar "freeVarsIn") (EApp (EApp (EVar "omFromNames") (EVar "b")) (EVar "omEmpty"))) (EVar "ex")))
(DTypeSig false "freeVarsIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsIn" (PWild (PCon "CLit" PWild)) (EListLit))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CVar" (PVar "x") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "b")) (EListLit) (EListLit (EVar "x"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "f")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeVarsIn") (EVar "b"))) (EVar "args"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CLam" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "freeVarsIn") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "b"))) (EVar "body")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PVar "b2") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (DoLet false false (PVar "fe1") (EIf (EVar "recF") (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "e1")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e1")))) (DoExpr (EBinOp "++" (EVar "fe1") (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "e2"))))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "b2") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "b"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "freeVarsBinds") (EVar "b2")) (EVar "binds")) (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "body"))))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "freeVarsStmts") (EVar "b")) (EVar "stmts")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "c")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "t"))) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "f"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "l")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "r"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "x")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "scrut")) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "arms"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "scrut")) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "arms"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "es")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "es")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "lo")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "hi"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "fields")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "base")) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "updates"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "base")) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "updates"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "es")))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "lo")) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "hi"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EApp (EApp (EVar "freeGivens") (EVar "b")) (EBinOp "::" (EVar "route") (EBinOp "++" (EVar "implRoutes") (EVar "methRoutes")))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CDict" (PVar "n") (PVar "routes"))) (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "b")) (EListLit) (EListLit (EVar "n"))) (EApp (EApp (EVar "freeGivens") (EVar "b")) (EVar "routes"))))
(DFunDef false "freeVarsIn" ((PVar "b") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e")))
(DTypeSig true "freeGivens" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeGivens" ((PVar "b") (PVar "routes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "b"))))) (EApp (EApp (EDictApp "flatMap") (EVar "givenNames")) (EVar "routes"))))
(DTypeSig true "freeVarsFields" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsFields" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsFields" ((PVar "b") (PCons (PCon "CField" PWild PWild (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsFields") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsList" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsList" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsList" ((PVar "b") (PCons (PVar "e") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e")) (EApp (EApp (EVar "freeVarsList") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsArms" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsArms" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsArms" ((PVar "b") (PCons (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "gfree") (PVar "b2")) (EApp (EApp (EVar "freeVarsGuards") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (EVar "guards"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "gfree") (EApp (EApp (EVar "freeVarsIn") (EVar "b2")) (EVar "body"))) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "rest"))))))
(DFunDef false "freeVarsArms" ((PVar "b") (PCons (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EVar "fst") (EApp (EApp (EVar "freeVarsGuards") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (EVar "guards"))) (EApp (EApp (EVar "freeVarsArms") (EVar "b")) (EVar "rest"))))
(DTypeSig false "freeVarsGuards" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "freeVarsGuards" ((PVar "b") (PList)) (ETuple (EListLit) (EVar "b")))
(DFunDef false "freeVarsGuards" ((PVar "b") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "fs") (PVar "b2")) (EApp (EApp (EVar "freeVarsGuards") (EVar "b")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "g")) (EVar "fs")) (EVar "b2")))))
(DFunDef false "freeVarsGuards" ((PVar "b") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "fs") (PVar "b2")) (EApp (EApp (EVar "freeVarsGuards") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "p"))) (EVar "b"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "e")) (EVar "fs")) (EVar "b2")))))
(DTypeSig true "freeVarsStmts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsStmts" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsStmts" ((PVar "b") (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsStmts") (EVar "b")) (EVar "rest"))))
(DFunDef false "freeVarsStmts" ((PVar "b") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsStmts") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "b"))) (EVar "rest"))))
(DFunDef false "freeVarsStmts" ((PVar "b") (PCons (PCon "CSAssign" PWild (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EVar "b")) (EVar "ex")) (EApp (EApp (EVar "freeVarsStmts") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsBinds" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsBinds" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsBinds" ((PVar "b") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsClauses") (EVar "b")) (EVar "clauses")) (EApp (EApp (EVar "freeVarsBinds") (EVar "b")) (EVar "rest"))))
(DTypeSig true "freeVarsClauses" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeVarsClauses" (PWild (PList)) (EListLit))
(DFunDef false "freeVarsClauses" ((PVar "b") (PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeVarsIn") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "b"))) (EVar "body")) (EApp (EApp (EVar "freeVarsClauses") (EVar "b")) (EVar "rest"))))
(DTypeSig true "bindNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindNames" ((PVar "bs")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "bs")))
(DTypeSig true "bindName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindName" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig true "trmcEligible" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))))))
(DFunDef false "trmcEligible" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "clauses")) (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "trmcClausesOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "clauses")) (EApp (EApp (EApp (EApp (EApp (EVar "trmcAnyCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "clauses"))))
(DTypeSig true "trmcClausesOk" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))))))
(DFunDef false "trmcClausesOk" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PTuple PWild (PVar "body")) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "trmcAnyCons" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))))))
(DFunDef false "trmcAnyCons" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyHasCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "trmcBodyOk" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "trmcBodyOk" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "c")) (EApp (EVar "go") (EVar "t"))) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild (PVar "rhs") (PVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "rhs")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "selfRefersToBinds") (EVar "self")) (EVar "binds"))) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "scrut")) (EApp (EApp (EApp (EApp (EApp (EVar "trmcArmsOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "arms")))) (clause ((PVar "ex")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "ex")) (EVar "True") (EIf (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "ex")) (EVar "True") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "ex"))))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "trmcArmsOk" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))))
(DFunDef false "trmcArmsOk" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "guards")) (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyOk") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "guards")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "trmcGuardsSelfFree" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool"))))
(DFunDef false "trmcGuardsSelfFree" (PWild (PList)) (EVar "True"))
(DFunDef false "trmcGuardsSelfFree" ((PVar "self") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "rest"))))
(DFunDef false "trmcGuardsSelfFree" ((PVar "self") (PCons (PCon "CGBind" PWild (PVar "c")) (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "trmcGuardsSelfFree") (EVar "self")) (EVar "rest"))))
(DTypeSig true "trmcBodyHasCons" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "trmcBodyHasCons" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "||" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CLetGroup" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "trmcArmsHaveCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "arms"))) (clause ((PVar "ex")) (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "ex"))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "trmcArmsHaveCons" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))))
(DFunDef false "trmcArmsHaveCons" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CArm" PWild PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "trmcBodyHasCons") (EVar "ic")) (EVar "ar")) (EVar "self")) (EVar "arity")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "isCtorTail" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))))
(DFunDef false "isCtorTail" (PWild PWild (PVar "self") (PVar "arity") (PCon "CBinPrim" (PLit (LString "::")) (PVar "head") (PVar "tail") PWild PWild)) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "head")) (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "tail"))))
(DFunDef false "isCtorTail" ((PVar "ic") (PVar "ar") (PVar "self") (PVar "arity") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "ctor") PWild) (PVar "fields")) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "ic") (EVar "ctor")) (EBinOp "==" (EApp (EVar "lengthS") (EVar "fields")) (EApp (EVar "ar") (EVar "ctor")))) (EBinOp ">=" (EApp (EVar "ar") (EVar "ctor")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "ctorTailFieldsOk") (EVar "self")) (EVar "arity")) (EVar "fields")) (EVar "False"))) (arm PWild () (EVar "False"))))
(DTypeSig true "ctorTailFieldsOk" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "ctorTailFieldsOk" ((PVar "self") (PVar "arity") (PVar "fields")) (EMatch (EApp (EVar "splitLastF") (EVar "fields")) (arm (PCon "Some" (PTuple (PVar "lead") (PVar "last"))) () (EBinOp "&&" (EApp (EApp (EVar "allSelfFreeF") (EVar "self")) (EVar "lead")) (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "last")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "allSelfFreeF" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "allSelfFreeF" (PWild (PList)) (EVar "True"))
(DFunDef false "allSelfFreeF" ((PVar "self") (PCons (PVar "x") (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "x")) (EApp (EApp (EVar "allSelfFreeF") (EVar "self")) (EVar "rest"))))
(DTypeSig true "splitLastF" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "splitLastF" ((PList)) (EVar "None"))
(DFunDef false "splitLastF" ((PList (PVar "x"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "x"))))
(DFunDef false "splitLastF" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "lead") (PVar "last"))) (ETuple (EBinOp "::" (EVar "x") (EVar "lead")) (EVar "last")))) (EApp (EVar "splitLastF") (EVar "rest"))))
(DTypeSig true "isSelfSatApp" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isSelfSatApp" ((PVar "self") (PVar "arity") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "isSelfHead") (EVar "self")) (EApp (EApp (EVar "CDict") (EVar "f")) (EVar "routes"))) (EApp (EVar "dictRoutesForwarded") (EVar "routes"))) (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "routes"))) (EVar "arity")))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "&&" (EApp (EApp (EVar "isSelfHead") (EVar "self")) (EVar "hd")) (EBinOp "||" (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EVar "arity")) (EApp (EApp (EApp (EApp (EVar "receiverSaturated") (EVar "self")) (EVar "arity")) (EVar "hd")) (EVar "args")))))))
(DTypeSig false "receiverSaturated" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "receiverSaturated" ((PCon "SelfByMethod" PWild PWild (PVar "n")) (PVar "arity") (PVar "hd") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "receiverDictCount") (EVar "hd")) (EVar "n"))) (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "args")) (EVar "n")) (EVar "arity"))))
(DFunDef false "receiverSaturated" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "receiverDictCount" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "receiverDictCount" ((PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild PWild (PVar "sups")) (PVar "implRoutes") (PVar "methRoutes")))) (EIf (EBinOp "&&" (EApp (EVar "dictRoutesForwarded") (EVar "methRoutes")) (EApp (EApp (EApp (EVar "ownFields") (EBinOp "++" (EVar "sups") (EVar "implRoutes"))) (ELit (LInt 0))) (ELit (LString "")))) (EBinOp "+" (EApp (EVar "listLen") (EVar "methRoutes")) (ELit (LInt 1))) (ELit (LInt 0))))
(DFunDef false "receiverDictCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "ownFields" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "ownFields" ((PList) PWild PWild) (EVar "True"))
(DFunDef false "ownFields" ((PCons (PCon "RProj" (PCon "RDict" (PVar "r")) (PList (PVar "i"))) (PVar "rest")) (PVar "from") (PVar "recv")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "from")) (EBinOp "||" (EBinOp "==" (EVar "recv") (ELit (LString ""))) (EBinOp "==" (EVar "r") (EVar "recv")))) (EApp (EApp (EApp (EVar "ownFields") (EVar "rest")) (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EVar "r"))))
(DFunDef false "ownFields" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "isSelfHead" (TyFun (TyCon "SelfRef") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isSelfHead" ((PCon "SelfByVar" (PVar "self")) (PCon "CVar" (PVar "f") PWild)) (EBinOp "==" (EVar "f") (EVar "self")))
(DFunDef false "isSelfHead" ((PCon "SelfByVar" (PVar "self")) (PCon "CDict" (PVar "f") PWild)) (EBinOp "==" (EVar "f") (EVar "self")))
(DFunDef false "isSelfHead" ((PCon "SelfByMethod" (PVar "method") (PVar "tag") PWild) (PCon "CMethod" (PVar "m") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "method")) (EBinOp "==" (EApp (EVar "instanceWord") (EVar "route")) (EApp (EVar "Some") (EVar "tag")))))
(DFunDef false "isSelfHead" (PWild PWild) (EVar "False"))
(DTypeSig false "dictRoutesForwarded" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool")))
(DFunDef false "dictRoutesForwarded" ((PList)) (EVar "True"))
(DFunDef false "dictRoutesForwarded" ((PCons (PCon "RDict" PWild) (PVar "rest"))) (EApp (EVar "dictRoutesForwarded") (EVar "rest")))
(DFunDef false "dictRoutesForwarded" ((PCons (PCon "RDictFwd" PWild) (PVar "rest"))) (EApp (EVar "dictRoutesForwarded") (EVar "rest")))
(DFunDef false "dictRoutesForwarded" (PWild) (EVar "False"))
(DTypeSig true "selfFree" (TyFun (TyCon "SelfRef") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "selfFree" ((PCon "SelfByVar" (PVar "self")) (PVar "ex")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "self")) (EApp (EApp (EVar "freeVars") (EListLit)) (EVar "ex")))) (EApp (EVar "not") (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))))
(DFunDef false "selfFree" ((PCon "SelfByMethod" (PVar "method") (PVar "tag") PWild) (PVar "ex")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex"))))
(DTypeSig true "mentionsSelfMethod" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethod" ((PVar "method") (PVar "tag") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "CMethod" (PVar "m") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "method")) (EBinOp "==" (EApp (EVar "instanceWord") (EVar "route")) (EApp (EVar "Some") (EVar "tag"))))) (clause ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "f")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag"))) (EVar "args")))) (clause ((PCon "CLam" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CLet" PWild PWild (PVar "rhs") (PVar "b"))) (EBinOp "||" (EApp (EVar "go") (EVar "rhs")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodBinds") (EVar "method")) (EVar "tag")) (EVar "binds")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodStmts") (EVar "method")) (EVar "tag")) (EVar "stmts"))) (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "go") (EVar "c")) (EApp (EVar "go") (EVar "t"))) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "l")) (EApp (EVar "go") (EVar "r")))) (clause ((PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EVar "go") (EVar "x"))) (clause ((PCon "CMatch" (PVar "s") (PVar "arms"))) (EBinOp "||" (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EVar "mentionsSelfMethodArms") (EVar "method")) (EVar "tag")) (EVar "arms")))) (clause ((PCon "CDecision" (PVar "s") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EVar "mentionsSelfMethodArms") (EVar "method")) (EVar "tag")) (EVar "arms")))) (clause ((PCon "CTuple" (PVar "xs"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodList") (EVar "method")) (EVar "tag")) (EVar "xs"))) (clause ((PCon "CList" (PVar "xs"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodList") (EVar "method")) (EVar "tag")) (EVar "xs"))) (clause ((PCon "CArray" (PVar "xs"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodList") (EVar "method")) (EVar "tag")) (EVar "xs"))) (clause ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "lo")) (EApp (EVar "go") (EVar "hi")))) (clause ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EVar "go") (EVar "lo")) (EApp (EVar "go") (EVar "hi")))) (clause ((PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EVar "mentionsSelfMethodFields") (EVar "method")) (EVar "tag")) (EVar "fields"))) (clause ((PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EVar "go") (EVar "ex"))) (clause ((PCon "CRecordUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EVar "go") (EVar "base")) (EApp (EApp (EApp (EVar "mentionsSelfMethodFields") (EVar "method")) (EVar "tag")) (EVar "ups")))) (clause ((PCon "CVariantUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EVar "go") (EVar "base")) (EApp (EApp (EApp (EVar "mentionsSelfMethodFields") (EVar "method")) (EVar "tag")) (EVar "ups")))) (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig true "mentionsSelfMethodList" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodList" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "x") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "x")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodArms" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodArms" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodGuards") (EVar "method")) (EVar "tag")) (EVar "guards")) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodGuards") (EVar "method")) (EVar "tag")) (EVar "guards")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodGuards" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodGuards" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "c")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CGBind" PWild (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "c")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodFields" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodFields" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CField" PWild PWild (PVar "v")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "v")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodStmts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodStmts" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "s") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodStmt") (EVar "method")) (EVar "tag")) (EVar "s")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodStmt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CStmt") (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodStmt" ((PVar "method") (PVar "tag") (PCon "CSExpr" (PVar "ex"))) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex")))
(DFunDef false "mentionsSelfMethodStmt" ((PVar "method") (PVar "tag") (PCon "CSLet" PWild PWild (PVar "ex"))) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex")))
(DFunDef false "mentionsSelfMethodStmt" ((PVar "method") (PVar "tag") (PCon "CSAssign" PWild (PVar "ex"))) (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "ex")))
(DTypeSig true "mentionsSelfMethodBinds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodBinds" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethodClauses") (EVar "method")) (EVar "tag")) (EVar "clauses")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfMethodClauses" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))))
(DFunDef false "mentionsSelfMethodClauses" ((PVar "method") (PVar "tag") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "mentionsSelfMethod") (EVar "method")) (EVar "tag")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "mentionsSelfDict" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CDict" (PVar "f") PWild)) (EBinOp "==" (EVar "f") (EVar "self")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "f")) (EApp (EApp (EVar "anyList") (EApp (EVar "mentionsSelfDict") (EVar "self"))) (EVar "args"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "b")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CLet" PWild PWild (PVar "rhs") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "rhs")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "b"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictBinds") (EVar "self")) (EVar "binds")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "b"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "mentionsSelfDictStmts") (EVar "self")) (EVar "stmts")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "t"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "f"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "l")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "r"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "x")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CMatch" (PVar "s") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "s")) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "arms"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CDecision" (PVar "s") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "s")) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "arms"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CTuple" (PVar "xs"))) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "xs")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CList" (PVar "xs"))) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "xs")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CArray" (PVar "xs"))) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "xs")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "lo")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "hi"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "lo")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "hi"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "fields")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "base")) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "ups"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "ups"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "base")) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "ups"))))
(DFunDef false "mentionsSelfDict" ((PVar "self") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "e")))
(DFunDef false "mentionsSelfDict" (PWild (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CMethod" PWild PWild))) (EVar "False"))
(DTypeSig false "mentionsSelfDictList" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictList" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictList" ((PVar "self") (PCons (PVar "x") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "x")) (EApp (EApp (EVar "mentionsSelfDictList") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictArms" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictArms" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictArms" ((PVar "self") (PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "guards")) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "body"))) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "rest"))))
(DFunDef false "mentionsSelfDictArms" ((PVar "self") (PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "guards")) (EApp (EApp (EVar "mentionsSelfDictArms") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictGuards" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictGuards" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictGuards" ((PVar "self") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "rest"))))
(DFunDef false "mentionsSelfDictGuards" ((PVar "self") (PCons (PCon "CGBind" PWild (PVar "c")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "c")) (EApp (EApp (EVar "mentionsSelfDictGuards") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictFields" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictFields" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictFields" ((PVar "self") (PCons (PCon "CField" PWild PWild (PVar "v")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "v")) (EApp (EApp (EVar "mentionsSelfDictFields") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictStmts" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictStmts" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictStmts" ((PVar "self") (PCons (PVar "s") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictStmt") (EVar "self")) (EVar "s")) (EApp (EApp (EVar "mentionsSelfDictStmts") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictStmt" (TyFun (TyCon "String") (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictStmt" ((PVar "self") (PCon "CSExpr" (PVar "ex"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DFunDef false "mentionsSelfDictStmt" ((PVar "self") (PCon "CSLet" PWild PWild (PVar "ex"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DFunDef false "mentionsSelfDictStmt" ((PVar "self") (PCon "CSAssign" PWild (PVar "ex"))) (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "ex")))
(DTypeSig false "mentionsSelfDictBinds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictBinds" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictBinds" ((PVar "self") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDictClauses") (EVar "self")) (EVar "clauses")) (EApp (EApp (EVar "mentionsSelfDictBinds") (EVar "self")) (EVar "rest"))))
(DTypeSig false "mentionsSelfDictClauses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool"))))
(DFunDef false "mentionsSelfDictClauses" (PWild (PList)) (EVar "False"))
(DFunDef false "mentionsSelfDictClauses" ((PVar "self") (PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "mentionsSelfDict") (EVar "self")) (EVar "body")) (EApp (EApp (EVar "mentionsSelfDictClauses") (EVar "self")) (EVar "rest"))))
(DTypeSig true "dropFirstN" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dropFirstN" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EVar "xs") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dropFirstN" (PWild (PList)) (EListLit))
(DFunDef false "dropFirstN" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "dropFirstN") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig true "selfRefersToBinds" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "selfRefersToBinds" (PWild (PList)) (EVar "False"))
(DFunDef false "selfRefersToBinds" ((PVar "self") (PCons (PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "rhs"))) (EApp (EApp (EVar "selfRefersToBinds") (EVar "self")) (EVar "rest"))))
(DFunDef false "selfRefersToBinds" ((PVar "self") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "selfRefersToBindClauses") (EVar "self")) (EVar "clauses")) (EApp (EApp (EVar "selfRefersToBinds") (EVar "self")) (EVar "rest"))))
(DTypeSig true "selfRefersToBindClauses" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool"))))
(DFunDef false "selfRefersToBindClauses" (PWild (PList)) (EVar "False"))
(DFunDef false "selfRefersToBindClauses" ((PVar "self") (PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "body"))) (EApp (EApp (EVar "selfRefersToBindClauses") (EVar "self")) (EVar "rest"))))
(DTypeSig true "consTailArgs" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "consTailArgs" ((PCon "CBinPrim" (PLit (LString "::")) PWild (PVar "tail") PWild PWild)) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "tail")) (EListLit)) (arm (PTuple PWild (PVar "args")) () (EVar "args"))))
(DFunDef false "consTailArgs" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "fields")) () (EMatch (EApp (EVar "splitLastF") (EVar "fields")) (arm (PCon "Some" (PTuple PWild (PVar "last"))) () (EMatch (EApp (EApp (EVar "flattenApp") (EVar "last")) (EListLit)) (arm (PTuple PWild (PVar "args")) () (EVar "args")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "ctorTailName" (TyFun (TyCon "CExpr") (TyCon "String")))
(DFunDef false "ctorTailName" ((PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (ELit (LString "Cons")))
(DFunDef false "ctorTailName" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "ctor") PWild) PWild) () (EVar "ctor")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "ctorTailIsCons" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "ctorTailIsCons" ((PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "ctorTailIsCons" (PWild) (EVar "False"))
(DTypeSig true "ctorTailLeadFields" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "ctorTailLeadFields" ((PCon "CBinPrim" (PLit (LString "::")) (PVar "head") PWild PWild PWild)) (EListLit (EVar "head")))
(DFunDef false "ctorTailLeadFields" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "fields")) () (EMatch (EApp (EVar "splitLastF") (EVar "fields")) (arm (PCon "Some" (PTuple (PVar "lead") PWild)) () (EVar "lead")) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "ctorTailSelfIdx" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "ctorTailSelfIdx" ((PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (ELit (LInt 1)))
(DFunDef false "ctorTailSelfIdx" ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "fields")) () (EBinOp "-" (EApp (EVar "lengthS") (EVar "fields")) (ELit (LInt 1))))))
(DData Public "DispGroup" () ((variant "DispGroup" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "dispRootOf" (TyFun (TyCon "DispGroup") (TyCon "String")))
(DFunDef false "dispRootOf" ((PCon "DispGroup" (PVar "root") PWild PWild)) (EVar "root"))
(DTypeSig true "dispMembersOf" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispMembersOf" ((PCon "DispGroup" PWild (PVar "members") PWild)) (EVar "members"))
(DTypeSig true "dispEntriesOf" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispEntriesOf" ((PCon "DispGroup" PWild PWild (PVar "entries"))) (EVar "entries"))
(DTypeSig true "dispGroupOf" (TyFun (TyApp (TyCon "List") (TyCon "DispGroup")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DispGroup")))))
(DFunDef false "dispGroupOf" ((PList) PWild) (EVar "None"))
(DFunDef false "dispGroupOf" ((PCons (PAs "grp" (PCon "DispGroup" PWild (PVar "members") PWild)) (PVar "rest")) (PVar "name")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "members")) (EApp (EVar "Some") (EVar "grp")) (EApp (EApp (EVar "dispGroupOf") (EVar "rest")) (EVar "name"))))
(DTypeSig true "clauseArityOf" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "clauseArityOf" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "clauseArityOf" ((PList)) (ELit (LInt 0)))
(DTypeSig true "clauseBodyOf" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBodyOf" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig true "armBody" (TyFun (TyCon "CArm") (TyCon "CExpr")))
(DFunDef false "armBody" ((PCon "CArm" PWild PWild (PVar "body"))) (EVar "body"))
(DFunDef false "armBody" ((PCon "CArmAlt" PWild PWild PWild)) (EApp (EVar "CLit") (EVar "LUnit")))
(DTypeSig true "allBoolGuards" (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool")))
(DFunDef false "allBoolGuards" ((PList)) (EVar "True"))
(DFunDef false "allBoolGuards" ((PCons (PCon "CGBool" PWild) (PVar "rest"))) (EApp (EVar "allBoolGuards") (EVar "rest")))
(DFunDef false "allBoolGuards" (PWild) (EVar "False"))
(DTypeSig true "lastStmtExpr" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "lastStmtExpr" ((PList)) (EVar "None"))
(DFunDef false "lastStmtExpr" ((PList (PCon "CSExpr" (PVar "ex")))) (EApp (EVar "Some") (EVar "ex")))
(DFunDef false "lastStmtExpr" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastStmtExpr") (EVar "rest")))
(DTypeSig true "dictCountUniform" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Bool")))
(DFunDef false "dictCountUniform" ((PList)) (EVar "True"))
(DFunDef false "dictCountUniform" ((PCons (PVar "pats") (PVar "rest"))) (EApp (EApp (EVar "dictCountUniformGo") (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "rest")))
(DTypeSig false "dictCountUniformGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyCon "Bool"))))
(DFunDef false "dictCountUniformGo" (PWild (PList)) (EVar "True"))
(DFunDef false "dictCountUniformGo" ((PVar "n") (PCons (PVar "pats") (PVar "rest"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EVar "n")) (EApp (EApp (EVar "dictCountUniformGo") (EVar "n")) (EVar "rest"))))
(DTypeSig true "methodSelf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "SelfRef")))))
(DFunDef false "methodSelf" ((PVar "method") (PVar "key") (PVar "pats")) (EApp (EApp (EApp (EVar "SelfByMethod") (EVar "method")) (EVar "key")) (EApp (EVar "leadingDictParams") (EVar "pats"))))
(DTypeSig true "dictUniformClauses" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "dictUniformClauses" ((PVar "clauses")) (EApp (EVar "dictCountUniform") (EApp (EApp (EMethodRef "map") (EVar "clausePatsOf")) (EVar "clauses"))))
(DTypeSig false "clausePatsOf" (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "clausePatsOf" ((PCon "CClause" (PVar "pats") PWild)) (EVar "pats"))
(DTypeSig true "dictUniformPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))
(DFunDef false "dictUniformPairs" ((PVar "pairs")) (EApp (EVar "dictCountUniform") (EApp (EApp (EMethodRef "map") (EVar "pairPatsOf")) (EVar "pairs"))))
(DTypeSig false "pairPatsOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "pairPatsOf" ((PTuple (PVar "pats") PWild)) (EVar "pats"))
(DTypeSig true "detectDispatchGroups" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "DispGroup"))))))))))
(DFunDef false "detectDispatchGroups" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "binds") (PVar "allBinds") (PVar "impls")) (EBlock (DoLet false false (PVar "fnSet") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (EVar "omEmpty"))) (DoLet false false (PVar "bindIx") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EVar "b")))) (EVar "binds")))) (EVar "omEmpty"))) (DoLet false false (PVar "consTargets") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "dispBindConsTargets") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "b")))) (EVar "binds"))) (EVar "omEmpty"))) (DoLet false false (PVar "varHeads") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EVar "dedup") (EApp (EApp (EVar "dispBindHeads") (EVar "cf")) (EVar "b")))))) (EVar "allBinds"))) (DoLet false false (PVar "headsMap") (EBinOp "++" (EVar "varHeads") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EApp (EVar "dispBindDictHeads") (EVar "cf")) (EVar "b"))))) (EVar "allBinds")))) (DoLet false false (PVar "implHeads") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "dispImplEntryHeads") (EVar "cf")) (EVar "e")))) (EVar "impls")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "dictHeads") (EVar "cf")) (EApp (EVar "entryBody") (EVar "e"))))) (EVar "impls"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispDetectGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EApp (EVar "helperGraph") (EVar "varHeads"))) (EVar "implHeads")) (EVar "consTargets")) (EVar "binds")) (EListLit)) (EVar "omEmpty")) (EVar "omEmpty")))))
(DTypeSig false "dispDetectGo" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "DispGroup")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "DispGroup")))))))))))))))))
(DFunDef false "dispDetectGo" (PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild (PList) (PVar "accepted") PWild PWild) (EApp (EVar "reverseL") (EVar "accepted")))
(DFunDef false "dispDetectGo" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "fnSet") (PVar "bindIx") (PVar "headsMap") (PVar "graph") (PVar "implHeads") (PVar "consTargets") (PCons (PVar "b") (PVar "rest")) (PVar "accepted") (PVar "claimed") (PVar "doomed")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispTryRoot") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "consTargets")) (EVar "claimed")) (EVar "doomed")) (EVar "b")) (arm (PTuple (PCon "Some" (PVar "grp")) (PVar "doomed2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispDetectGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "consTargets")) (EVar "rest")) (EBinOp "::" (EVar "grp") (EVar "accepted"))) (EApp (EApp (EVar "omFromNames") (EApp (EVar "dispMembersOf") (EVar "grp"))) (EVar "claimed"))) (EVar "doomed2"))) (arm (PTuple (PCon "None") (PVar "doomed2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispDetectGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "fnSet")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "consTargets")) (EVar "rest")) (EVar "accepted")) (EVar "claimed")) (EVar "doomed2")))))
(DTypeSig false "dispTryRoot" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyTuple (TyApp (TyCon "Option") (TyCon "DispGroup")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))))))))
(DFunDef false "dispTryRoot" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "fnSet") (PVar "bindIx") (PVar "headsMap") (PVar "graph") (PVar "implHeads") (PVar "consTargets") (PVar "claimed") (PVar "doomed") (PCon "CBind" (PVar "root") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EVar "dictUniformClauses") (EVar "clauses"))) (EApp (EApp (EVar "omHasKey") (EVar "root")) (EVar "consTargets"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "root")) (EVar "claimed")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "root")) (EVar "doomed")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGrow") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "fnSet")) (EVar "claimed")) (EVar "root")) (EListLit (EVar "root"))) (EListLit)) (EListLit (EVar "root"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "root")) (ELit LUnit)) (EVar "omEmpty"))) (EVar "omEmpty")) (EVar "doomed")) (arm (PTuple (PCon "Some" (PVar "members")) (PVar "doomed2")) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispValidate") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "s1")) (EVar "bindIx")) (EVar "headsMap")) (EVar "graph")) (EVar "implHeads")) (EVar "claimed")) (EVar "root")) (EVar "arity")) (EVar "clauses")) (EVar "members")) (EVar "doomed2"))) (arm (PTuple (PCon "None") (PVar "doomed2")) () (ETuple (EVar "None") (EVar "doomed2")))) (ETuple (EVar "None") (EVar "doomed"))))))
(DTypeSig false "dispValidate" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "DispGroup"))))))))))))))))
(DFunDef false "dispValidate" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "s1") (PVar "bindIx") (PVar "headsMap") (PVar "graph") (PVar "implHeads") (PVar "claimed") (PVar "root") (PVar "arity") (PVar "clauses") (PVar "members")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "claimed")))) (EVar "members")) (EVar "None") (EBlock (DoLet false false (PVar "memberSet") (EApp (EApp (EVar "omFromNames") (EVar "members")) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGroupHasSpineCons") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "memberSet")) (EVar "members"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EVar "members") (EListLit (EVar "root"))) (EApp (EApp (EApp (EVar "s1") (EVar "root")) (EVar "arity")) (EVar "clauses"))) (EVar "None") (EBlock (DoLet false false (PVar "offEdge") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispMemberNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "memberSet")) (EVar "m")))) (EVar "members"))) (DoLet false false (PVar "helpers") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "offEdge"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "reachesMember") (EVar "graph")) (EVar "memberSet")) (EVar "helpers")) (EVar "None") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "memberSet")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "dictHeads") (EVar "cf"))) (EVar "offEdge"))) (EVar "None") (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EApp (EVar "dispEntries") (EVar "root")) (EVar "memberSet")) (EVar "headsMap")) (EVar "implHeads")) (EVar "members"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "DispGroup") (EVar "root")) (EVar "members")) (EVar "entries")))))))))))))))
(DTypeSig false "dispEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "dispEntries" ((PVar "root") (PVar "memberSet") (PVar "headsMap") (PVar "implHeads") (PVar "members")) (EBlock (DoLet false false (PVar "innerSet") (EApp (EApp (EVar "omDelete") (EVar "root")) (EVar "memberSet"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "innerSet")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "outside") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "innerSet")))) (EVar "implHeads")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "dispEntryRefs") (EVar "memberSet")) (EVar "innerSet")) (EVar "p")))) (EVar "headsMap")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "outside")))) (EVar "members"))))))))
(DTypeSig false "dispEntryRefs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispEntryRefs" ((PVar "memberSet") (PVar "innerSet") (PTuple (PVar "name") (PVar "heads"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "memberSet")) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "innerSet")))) (EVar "heads"))))
(DData Private "HelperGraph" () ((variant "HelperGraph" (ConNamed (field "callees" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ranks" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig false "helperGraph" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "HelperGraph")))
(DFunDef false "helperGraph" ((PVar "varHeads")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "varHeads"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoLet false false (PVar "callees") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "known")))) (EApp (EVar "snd") (EVar "p")))))) (EVar "varHeads")))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "HelperGraph" ((fa "callees" (EVar "callees")) (fa "ranks" (EApp (EApp (EApp (EVar "rankComponents") (ELit (LInt 0))) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "callees"))) (EVar "omEmpty"))))))))
(DTypeSig false "rankComponents" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "rankComponents" (PWild (PList) (PVar "ranks")) (EVar "ranks"))
(DFunDef false "rankComponents" ((PVar "i") (PCons (PVar "names") (PVar "rest")) (PVar "ranks")) (EApp (EApp (EApp (EVar "rankComponents") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc")))) (EVar "ranks")) (EVar "names"))))
(DTypeSig false "reachesMember" (TyFun (TyCon "HelperGraph") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "reachesMember" ((PVar "graph") (PVar "members") (PVar "starts")) (EMatch (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "graph") "ranks")))) (EApp (EVar "omKeys") (EVar "members"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "r") (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "reachesAbove") (EVar "graph")) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "min")) (EVar "r")) (EVar "rest"))) (EVar "members")) (EVar "starts")))))
(DTypeSig false "reachesAbove" (TyFun (TyCon "HelperGraph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "reachesAbove" ((PVar "graph") (PVar "lowest") (PVar "members") (PVar "starts")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "False")) (clause ((PCons (PVar "h") (PVar "rest")) (PVar "visited")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "members")) (EVar "True") (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "h")) (EVar "visited")) (EBinOp "<" (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "graph") "ranks"))) (EVar "lowest"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "visited")) (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "graph") "callees"))) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "h")) (ELit LUnit)) (EVar "visited")))))))) (EApp (EApp (EVar "go") (EVar "starts")) (EVar "omEmpty"))))
(DTypeSig true "dispPeelCons" (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "dispPeelCons" ((PCon "CBinPrim" (PLit (LString "::")) (PVar "h") (PVar "t") PWild PWild)) (EBlock (DoLet false false (PTuple (PVar "hs") (PVar "b")) (EApp (EVar "dispPeelCons") (EVar "t"))) (DoExpr (ETuple (EBinOp "::" (EVar "h") (EVar "hs")) (EVar "b")))))
(DFunDef false "dispPeelCons" ((PVar "e")) (ETuple (EListLit) (EVar "e")))
(DTypeSig true "dispCallee" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "dispCallee" ((PVar "cf") (PVar "e")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "e")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EApp (EVar "Some") (ETuple (EApp (EVar "cf") (EVar "f")) (EListLit) (EVar "args")))) (arm (PTuple (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args")) () (EApp (EVar "Some") (ETuple (EApp (EVar "cf") (EVar "f")) (EVar "routes") (EVar "args")))) (arm PWild () (EVar "None"))))
(DTypeSig true "dispSaturates" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "dispSaturates" ((PVar "arity") (PVar "routes") (PVar "args")) (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args"))) (EVar "arity")))
(DTypeSig true "dispSpineParts" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))))
(DFunDef false "dispSpineParts" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "ok") (PVar "e")) (EMatch (EApp (EVar "dispPeelCons") (EVar "e")) (arm (PTuple (PList) PWild) () (EVar "None")) (arm (PTuple (PVar "heads") (PVar "bottom")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "dispCallee") (EVar "cf")) (EVar "bottom"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "f") (PVar "routes") (PVar "args")) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "ok") (EVar "f")) (EApp (EVar "isFn") (EVar "f"))) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EVar "fa") (EVar "f"))) (EVar "routes")) (EVar "args"))) (EApp (EVar "Some") (ETuple (EVar "heads") (EVar "f") (EVar "routes") (EVar "args"))) (EVar "None")))))))))
(DTypeSig false "dispBindConsTargets" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "dispBindConsTargets" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "dispExprConsTargets") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "dispExprConsTargets" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "dispExprConsTargets" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "other0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "++" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "ex")) () (EApp (EVar "go") (EVar "ex"))) (arm (PCon "None") () (EListLit)))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EVar "go") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))) (clause ((PVar "other")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "dispSpineParts") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnSet")))) (EVar "other")) (arm (PCon "Some" (PTuple PWild (PVar "f") PWild PWild)) () (EListLit (EVar "f"))) (arm (PCon "None") () (EListLit)))))) (EApp (EVar "go") (EVar "other0"))))
(DTypeSig true "dispCallsRoot" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "dispCallsRoot" ((PVar "cf") (PVar "root") (PVar "e")) (EApp (EApp (EVar "contains") (EVar "root")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e"))))
(DTypeSig true "allCallHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CVar" (PVar "f") PWild)) (EListLit (EApp (EVar "cf") (EVar "f"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "f")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "args"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "b")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e1")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e2"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "bd")) (EApp (EApp (EVar "dispBindHeads") (EVar "cf")) (EVar "bd")))) (EVar "binds")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "b"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allCallHeadsStmt") (EVar "cf"))) (EVar "stmts")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "c")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "t"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "f"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "l")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "r"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "x")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CMatch" (PVar "s") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "s")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allArmHeads") (EVar "cf"))) (EVar "arms"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CDecision" (PVar "s") (PVar "arms") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "s")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allArmHeads") (EVar "cf"))) (EVar "arms"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "es")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CList" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "es")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CArray" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "allCallHeads") (EVar "cf"))) (EVar "es")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "f")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "dispFieldExpr") (EVar "f"))))) (EVar "fs")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "x")))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "base")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "f")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "dispFieldExpr") (EVar "f"))))) (EVar "fs"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "base")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "f")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "dispFieldExpr") (EVar "f"))))) (EVar "fs"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "lo")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "hi"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "lo")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "hi"))))
(DFunDef false "allCallHeads" ((PVar "cf") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DFunDef false "allCallHeads" (PWild (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EListLit))
(DTypeSig false "dictHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dictHeads" ((PVar "cf") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "x")) (EMatch (EVar "x") (arm (PCon "CDict" (PVar "f") PWild) () (EBinOp "::" (EApp (EVar "cf") (EVar "f")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EListLit)) (EVar "e")))
(DTypeSig false "dispBindDictHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispBindDictHeads" ((PVar "cf") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "dictHeads") (EVar "cf")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "allArmHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allArmHeads" ((PVar "cf") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "dispGuardHeads") (EVar "cf"))) (EVar "guards")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "body"))))
(DFunDef false "allArmHeads" ((PVar "cf") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "dispGuardHeads") (EVar "cf"))) (EVar "guards")))
(DTypeSig false "dispGuardHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispGuardHeads" ((PVar "cf") (PCon "CGBool" (PVar "c"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "c")))
(DFunDef false "dispGuardHeads" ((PVar "cf") (PCon "CGBind" PWild (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DTypeSig false "dispBindHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispBindHeads" ((PVar "cf") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "dispImplEntryHeads" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dispImplEntryHeads" ((PVar "cf") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "body")))
(DFunDef false "dispImplEntryHeads" ((PVar "cf") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "body")))
(DTypeSig false "allCallHeadsStmt" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allCallHeadsStmt" ((PVar "cf") (PCon "CSExpr" (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DFunDef false "allCallHeadsStmt" ((PVar "cf") (PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DFunDef false "allCallHeadsStmt" ((PVar "cf") (PCon "CSAssign" PWild (PVar "e"))) (EApp (EApp (EVar "allCallHeads") (EVar "cf")) (EVar "e")))
(DTypeSig false "dispFieldExpr" (TyFun (TyCon "CField") (TyCon "CExpr")))
(DFunDef false "dispFieldExpr" ((PCon "CField" PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "dispGrow" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))))))))
(DFunDef false "dispGrow" (PWild PWild PWild PWild PWild PWild PWild (PList) (PList) (PVar "accRev") PWild PWild (PVar "doomed")) (ETuple (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "accRev"))) (EVar "doomed")))
(DFunDef false "dispGrow" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "fnSet") (PVar "claimed") (PVar "root") (PList) (PVar "back") (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "doomed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGrow") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "fnSet")) (EVar "claimed")) (EVar "root")) (EApp (EVar "reverseL") (EVar "back"))) (EListLit)) (EVar "accRev")) (EVar "accSet")) (EVar "parents")) (EVar "doomed")))
(DFunDef false "dispGrow" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "fnSet") (PVar "claimed") (PVar "root") (PCons (PVar "m") (PVar "rest")) (PVar "back") (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "doomed")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "bindIx")) (arm (PCon "None") () (ETuple (EVar "None") (EVar "doomed"))) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "dictUniformClauses") (EVar "clauses"))) (ETuple (EVar "None") (EVar "doomed")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispMemberTailsOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "clauses")) (arm (PCon "None") () (ETuple (EVar "None") (EVar "doomed"))) (arm (PCon "Some" (PVar "newMembers")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispAddNew") (EVar "newMembers")) (EVar "claimed")) (EVar "doomed")) (EVar "m")) (EVar "accRev")) (EVar "accSet")) (EVar "parents")) (EListLit)) (arm (PCon "None") () (ETuple (EVar "None") (EApp (EApp (EApp (EVar "dispMarkDoomed") (EVar "parents")) (EVar "m")) (EVar "doomed")))) (arm (PCon "Some" (PTuple (PVar "accRev2") (PVar "accSet2") (PVar "parents2") (PVar "addedRev"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispGrow") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "fnSet")) (EVar "claimed")) (EVar "root")) (EVar "rest")) (EBinOp "++" (EVar "addedRev") (EVar "back"))) (EVar "accRev2")) (EVar "accSet2")) (EVar "parents2")) (EVar "doomed"))))))))))
(DTypeSig false "dispAddNew" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))))))
(DFunDef false "dispAddNew" ((PList) PWild PWild PWild (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "addedRev")) (EApp (EVar "Some") (ETuple (EVar "accRev") (EVar "accSet") (EVar "parents") (EVar "addedRev"))))
(DFunDef false "dispAddNew" ((PCons (PVar "n") (PVar "rest")) (PVar "claimed") (PVar "doomed") (PVar "m") (PVar "accRev") (PVar "accSet") (PVar "parents") (PVar "addedRev")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "accSet")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispAddNew") (EVar "rest")) (EVar "claimed")) (EVar "doomed")) (EVar "m")) (EVar "accRev")) (EVar "accSet")) (EVar "parents")) (EVar "addedRev")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "claimed")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "doomed"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispAddNew") (EVar "rest")) (EVar "claimed")) (EVar "doomed")) (EVar "m")) (EBinOp "::" (EVar "n") (EVar "accRev"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "accSet"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "m")) (EVar "parents"))) (EBinOp "::" (EVar "n") (EVar "addedRev"))))))
(DTypeSig false "dispMarkDoomed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "dispMarkDoomed" ((PVar "parents") (PVar "m") (PVar "doomed")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "doomed")) (EVar "doomed") (EBlock (DoLet false false (PVar "d2") (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (ELit LUnit)) (EVar "doomed"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "parents")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EApp (EVar "dispMarkDoomed") (EVar "parents")) (EVar "p")) (EVar "d2"))) (arm (PCon "None") () (EVar "d2")))))))
(DTypeSig false "dispMemberTailsOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "dispMemberTailsOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "clauses")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispClausesGo") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "clauses")) (EListLit)))
(DTypeSig false "dispClausesGo" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispClausesGo" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "xs0") (PVar "found0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "found")) (EApp (EVar "Some") (EVar "found"))) (clause ((PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest")) (PVar "found")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispLeavesOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "body")) (EVar "found")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "found2")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "found2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "found0"))))
(DTypeSig false "dispLeavesOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispLeavesOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "other0") (PVar "found0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f")) (PVar "found")) (EMatch (EApp (EApp (EVar "go") (EVar "t")) (EVar "found")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "f2")) () (EApp (EApp (EVar "go") (EVar "f")) (EVar "f2"))))) (clause ((PCon "CLet" (PCon "False") (PCon "PVar" PWild PWild PWild) PWild (PVar "b")) (PVar "found")) (EApp (EApp (EVar "go") (EVar "b")) (EVar "found"))) (clause ((PCon "CLet" (PCon "False") (PCon "PWild") PWild (PVar "b")) (PVar "found")) (EApp (EApp (EVar "go") (EVar "b")) (EVar "found"))) (clause ((PCon "CBlock" (PVar "stmts")) (PVar "found")) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "ex")) () (EApp (EApp (EVar "go") (EVar "ex")) (EVar "found"))) (arm (PCon "None") () (EVar "None")))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild) (PVar "found")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispArmsOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "arms")) (EVar "found"))) (clause ((PVar "other") (PVar "found")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispLeafOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "other")) (EVar "found"))))) (EApp (EApp (EVar "go") (EVar "other0")) (EVar "found0"))))
(DTypeSig false "dispArmsOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispArmsOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "xs0") (PVar "found0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "found")) (EApp (EVar "Some") (EVar "found"))) (clause ((PCons (PCon "CArm" PWild (PVar "guards") (PVar "body")) (PVar "rest")) (PVar "found")) (EIf (EApp (EVar "not") (EApp (EVar "allBoolGuards") (EVar "guards"))) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispLeavesOk") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "fnSet")) (EVar "root")) (EVar "body")) (EVar "found")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "f2")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "f2")))))) (clause ((PCons (PCon "CArmAlt" PWild (PVar "guards") PWild) (PVar "rest")) (PVar "found")) (EIf (EApp (EVar "allBoolGuards") (EVar "guards")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "found")) (EVar "None"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "found0"))))
(DTypeSig false "dispLeafOk" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "dispLeafOk" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "fnSet") (PVar "root") (PVar "e") (PVar "found")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "dispSpineParts") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnSet")))) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "heads") (PVar "f") PWild PWild)) () (EIf (EApp (EApp (EVar "anyListM") (ELam ((PVar "h")) (EApp (EApp (EApp (EVar "dispCallsRoot") (EVar "cf")) (EVar "root")) (EVar "h")))) (EVar "heads")) (EVar "None") (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "found"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "dispCallee") (EVar "cf")) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnSet")) (EApp (EVar "isFn") (EVar "f"))) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EVar "fa") (EVar "f"))) (EVar "routes")) (EVar "args"))) (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "found"))) (EIf (EApp (EApp (EApp (EVar "dispLeafIsBase") (EVar "cf")) (EVar "root")) (EVar "e")) (EApp (EVar "Some") (EVar "found")) (EVar "None")))) (arm (PCon "None") () (EIf (EApp (EApp (EApp (EVar "dispLeafIsBase") (EVar "cf")) (EVar "root")) (EVar "e")) (EApp (EVar "Some") (EVar "found")) (EVar "None")))))))
(DTypeSig false "dispLeafIsBase" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "dispLeafIsBase" ((PVar "cf") (PVar "root") (PVar "e")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "dispCallsRoot") (EVar "cf")) (EVar "root")) (EVar "e"))))
(DTypeSig false "dispGroupHasSpineCons" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "dispGroupHasSpineCons" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "memberSet") (PVar "members")) (EApp (EApp (EVar "anyListM") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispMemberHasSpineCons") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "bindIx")) (EVar "memberSet")) (EVar "m")))) (EVar "members")))
(DTypeSig false "dispMemberHasSpineCons" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))))))
(DFunDef false "dispMemberHasSpineCons" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "memberSet") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "bindIx")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "cs") PWild PWild)) () (EApp (EApp (EVar "anyListM") (ELam ((PVar "c")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EApp (EVar "dispExprConsTargets") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EApp (EVar "clauseBodyOf") (EVar "c")))))) (EVar "cs"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "dispMemberNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))))))
(DFunDef false "dispMemberNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "bindIx") (PVar "memberSet") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "bindIx")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "dispNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "dispNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "dispNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "memberSet") (PVar "leaf0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "::" (EVar "c") (EBinOp "++" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f"))))) (clause ((PCon "CLet" (PCon "False") (PCon "PVar" PWild PWild PWild) (PVar "rhs") (PVar "b"))) (EBinOp "::" (EVar "rhs") (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CLet" (PCon "False") (PCon "PWild") (PVar "rhs") (PVar "b"))) (EBinOp "::" (EVar "rhs") (EApp (EVar "go") (EVar "b")))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EApp (EVar "dispStmtNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "stmts"))) (clause ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "::" (EVar "scrut") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "dispArmNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "a")))) (EVar "arms")))) (clause ((PVar "leaf")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "dispSpineParts") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "memberSet")))) (EVar "leaf")) (arm (PCon "Some" (PTuple (PVar "heads") PWild PWild (PVar "args"))) () (EBinOp "++" (EVar "heads") (EVar "args"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "dispCallee") (EVar "cf")) (EVar "leaf")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "memberSet")) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EVar "fa") (EVar "f"))) (EVar "routes")) (EVar "args"))) (EVar "args") (EListLit (EVar "leaf")))) (arm (PCon "None") () (EListLit (EVar "leaf"))))))))) (EApp (EVar "go") (EVar "leaf0"))))
(DTypeSig false "dispArmNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "dispArmNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "memberSet") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "dispGuardExpr")) (EVar "guards")) (EApp (EApp (EApp (EApp (EApp (EVar "dispNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "body"))))
(DFunDef false "dispArmNonTailExprs" (PWild PWild PWild PWild (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EMethodRef "map") (EVar "dispGuardExpr")) (EVar "guards")))
(DTypeSig false "dispGuardExpr" (TyFun (TyCon "CGuard") (TyCon "CExpr")))
(DFunDef false "dispGuardExpr" ((PCon "CGBool" (PVar "c"))) (EVar "c"))
(DFunDef false "dispGuardExpr" ((PCon "CGBind" PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "dispStmtNonTailExprs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "dispStmtNonTailExprs" ((PVar "cf") (PVar "isFn") (PVar "fa") (PVar "memberSet") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EApp (EVar "dispNonTailExprs") (EVar "cf")) (EVar "isFn")) (EVar "fa")) (EVar "memberSet")) (EVar "ex"))) (clause ((PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EVar "stmtExpr") (EVar "s")) (EApp (EVar "go") (EVar "rest")))) (clause ((PList)) (EListLit)))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "anyListM" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "anyListM" (PWild (PList)) (EVar "False"))
(DFunDef false "anyListM" ((PVar "p") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "p") (EVar "x"))) (DoExpr (EIf (EVar "h") (EVar "True") (EApp (EApp (EVar "anyListM") (EVar "p")) (EVar "rest"))))))
(DData Public "TrmcVerdicts" () ((variant "TrmcVerdicts" (ConNamed (field "eligibleFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "eligibleImpls" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "isTrmcFn" (TyFun (TyCon "TrmcVerdicts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isTrmcFn" ((PVar "v") (PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "v") "eligibleFns")))
(DTypeSig true "isTrmcImpl" (TyFun (TyCon "TrmcVerdicts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isTrmcImpl" ((PVar "v") (PVar "method") (PVar "key")) (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key"))) (EFieldAccess (EVar "v") "eligibleImpls")))
