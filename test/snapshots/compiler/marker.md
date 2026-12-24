# META
source_lines=671
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted method_marker stage.
-- Runs after desugar, before typecheck.  Rewrites every interface-method
-- occurrence `EVar m` to `EMethodRef m`, and every user constrained-function
-- occurrence `EVar f` (signature carries `=>`) to `EDictApp f` (the typecheck-
-- filled ref the reference carries is irrelevant pre-typecheck, so the
-- self-host nodes hold just the name).  Backtick infix `a \`f\` b` (EInfix) with
-- a marked operator lowers to the prefix application of the marked reference.
--
-- Both name sets are unioned over the prelude (core.mdk, passed in) and the
-- target program, mirroring the reference's `[Prelude.program; prog]`.  The
-- bottom-up traversal engine is reused from desugar (mapProg).
--
-- Validated by the parse_fixtures family's `mark` stage (test/diff_compiler_snapshot_frontend_test.mdk).
-- NOTE: the prelude-shadowing logic (Phase 78a/78b) is not yet ported — it is
-- added incrementally for the corpus files that shadow prelude names.

import frontend.ast.{
  ifaceMethodName,
  patBindings,
  Lit(..),
  Ty(..),
  Constraint(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  InterpPart(..),
  GuardArm(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  Route(..),
  Expr(..),
  UseMember(..),
  UsePath(..),
  Loc,
  PropParam(..),
  MethodDefault(..),
  IfaceMethod(..),
  Super(..),
  Require(..),
  ImplMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
}
import frontend.desugar.{mapExpr, mapDecl}
import frontend.visibility.{directIn, nsValues}
import support.util.{anyList, contains}
import support.ordmap.{OrdMap, omHasKey, omFromNames, omEmpty}

-- ── Name-set collection ───────────────────────────────────────────────────
-- Interface method names declared across the decls (DInterface methods).
interfaceMethodNames : List Decl -> List String
interfaceMethodNames [] = []
interfaceMethodNames ((DInterface { methods, ... }) :: rest) =
  map ifaceMethodName methods ++ interfaceMethodNames rest
interfaceMethodNames (_ :: rest) = interfaceMethodNames rest

-- Names of functions whose declared signature carries a constraint (`Foo a =>`).
constrainedFnNames : List Decl -> List String
constrainedFnNames [] = []
constrainedFnNames ((DTypeSig _ name ty _) :: rest) =
  constrainedAdd name ty (constrainedFnNames rest)
constrainedFnNames (_ :: rest) = constrainedFnNames rest

constrainedAdd : String -> Ty -> List String -> List String
constrainedAdd name (TyConstrained _ _) acc = name :: acc
constrainedAdd _ _ acc = acc

-- ── The marking rewrite ───────────────────────────────────────────────────
-- Method names take precedence over constrained-function names.
-- `methods` is an `OrdMap Unit` membership set (built ONCE per file in
-- `markWith`, below) rather than a `List String` — every var/op node in the
-- program does a `methods` lookup, so with a flat list of ALL interface-method
-- names that was an O(sites x pool) List-as-set scan (#953). `constrained` is
-- ALSO an `OrdMap Unit` membership set (#1017 — mirrors #953: markVar/markInfix
-- run per var/op node, so a `List String` scan was the same shape). It is
-- built ONCE, at the end of `markWith` below, from a `List String` — every
-- OTHER consultation site in this file (`keepIn`/`keepNotIn`, at `shadowRenames`
-- and the droppable-fn computation) operates on the LIST form that builds
-- `constrained`, never on `constrained` itself, so those sites are untouched by
-- this conversion and a list remains the right shape for them.
markNode : OrdMap Unit -> OrdMap Unit -> Expr -> Expr
markNode methods constrained (EVar x) = markVar methods constrained x
markNode methods constrained (EInfix op l r) =
  markInfix methods constrained op l r
markNode _ _ e = e

markVar : OrdMap Unit -> OrdMap Unit -> String -> Expr
markVar methods constrained x
  | omHasKey x methods = EMethodRef x
  | omHasKey x constrained = EDictApp x
  | otherwise = EVar x

markInfix : OrdMap Unit -> OrdMap Unit -> String -> Expr -> Expr -> Expr
markInfix methods constrained op l r
  | omHasKey op methods = EApp (EApp (EMethodRef op) l) r
  | omHasKey op constrained = EApp (EApp (EDictApp op) l) r
  | otherwise = EInfix op l r

markProgram : OrdMap Unit -> OrdMap Unit -> List Decl -> List Decl
markProgram methods constrained prog = map (markDecl methods constrained) prog

-- mapDecl reaches a top-level `let rec` body, so a constrained-fn reference or
-- interface-method occurrence inside it is marked like any other body.
markDecl : OrdMap Unit -> OrdMap Unit -> Decl -> Decl
markDecl methods constrained d = mapDecl (markNode methods constrained) d

-- ── Phase 78b: shadow_rename ──────────────────────────────────────────────
-- A user top-level function whose name collides with a prelude interface method
-- (e.g. map.mdk's standalone `isEmpty` vs `Foldable.isEmpty`) is renamed to
-- `name#shadow` at its definition + reference sites, so its uses aren't marked
-- as the interface method.  (The reference also excludes names that are locally
-- rebound elsewhere — a method name that is ALSO bound by a local pattern
-- (let/lambda/match binder) is excluded from the rename, because shadowRename's
-- plain substitution renames the top-level def + reference sites but NOT the
-- local binder, so a body reference under the local `let name = …` would
-- mis-resolve to the renamed top-level def instead of the in-scope local.)
shadowRename : List String -> List Decl -> List Decl
shadowRename preludeMethods prog =
  applyRenames (shadowRenames preludeMethods prog) prog

shadowRenames : List String -> List Decl -> List String
shadowRenames preludeMethods prog =
  keepNotIn (localBoundNames prog) (keepIn preludeMethods (userValueNames prog))

userValueNames : List Decl -> List String
userValueNames [] = []
userValueNames ((DFunDef _ n _ _ _ _) :: rest) = n :: userValueNames rest
userValueNames (_ :: rest) = userValueNames rest

keepIn : List String -> List String -> List String
keepIn _ [] = []
keepIn pool (x :: xs)
  | contains x pool = x :: keepIn pool xs
  | otherwise = keepIn pool xs

applyRenames : List String -> List Decl -> List Decl
applyRenames [] prog = prog
applyRenames renames prog = map (renameDecl renames) prog

renameDecl : List String -> Decl -> Decl
renameDecl renames (DFunDef pub n ps body site bid) =
  DFunDef pub (subName renames n) ps (mapExpr (renameVar renames) body) site bid
renameDecl renames (DTypeSig pub n t site) =
  DTypeSig pub (subName renames n) t site
renameDecl renames d = mapDecl (renameVar renames) d

renameVar : List String -> Expr -> Expr
renameVar renames (EVar x) = EVar (subName renames x)
renameVar renames (EMethodRef x) = EMethodRef (subName renames x)
renameVar renames (EDictApp x) = EDictApp (subName renames x)
renameVar _ e = e

subName : List String -> String -> String
subName renames x
  | contains x renames = x ++ "#shadow"
  | otherwise = x

-- ── Phase 78a: prelude plain-function shadow → drop from constrained set ──
-- A prelude *constrained* plain function (e.g. `count : Foldable t => …`) that
-- a user file shadows with its own (unconstrained) definition must NOT mark the
-- user's references as EDictApp.  Mirror of mark_with_prelude's adjustment:
-- remove from the constrained set any *droppable* prelude plain-fn name the user
-- shadows and does not itself re-declare constrained.  "Droppable" = not
-- referenced by any other prelude decl: count/find (vector/array) are
-- droppable and get removed; clamp (used in a core prop) is NOT, so guards.mdk's
-- shadow doesn't remove it and its `clamp` references stay marked.
preludePlainFnNames : List Decl -> List String
preludePlainFnNames prelude =
  keepNotIn (interfaceMethodNames prelude) (allFunDefNames prelude)

allFunDefNames : List Decl -> List String
allFunDefNames [] = []
allFunDefNames ((DFunDef _ n _ _ _ _) :: rest) = n :: allFunDefNames rest
allFunDefNames (_ :: rest) = allFunDefNames rest

-- keep the names in the second list that are NOT in the first
keepNotIn : List String -> List String -> List String
keepNotIn _ [] = []
keepNotIn pool (x :: xs)
  | contains x pool = keepNotIn pool xs
  | otherwise = x :: keepNotIn pool xs

-- ── #1375 clause (b): interface method shadows a prelude standalone ───────
-- The INVERSE direction of Phase 78b's `shadowRename` rule above.  78b is about
-- a user *standalone* colliding with a prelude *interface method*; this is a
-- user *interface method* colliding with a prelude *standalone* (`count`,
-- `find`, …).  Under #1375's adopted clause (a) the bare name then denotes the
-- INTERFACE METHOD, so the prelude function is no longer reachable by its bare
-- name anywhere in the module — well-defined, but silent until now.  Clause (b)
-- says it must not be silent; the diagnostic is wired in
-- `compiler/driver/diagnostics.mdk` (`W-PRELUDE-METHOD-SHADOW`).
--
-- Both directions live in this file on purpose: they are auditable as a SET
-- only if they sit together.
--
-- There is NO table here.  This is a pure function of two decl lists, evaluated
-- per (module, prelude) pair and consumed immediately, so there is no key to
-- mis-scope.  The prelude side is an `OrdMap` membership set (`omHasKey`), never
-- a `contains` over a `List` — every quadratic found in this tree so far was a
-- `List` used as a set.
--
-- Yields (interfaceName, methodName, methodNameLoc) per collision, in
-- declaration order.  A module with no collision yields `[]`, so its output is
-- byte-identical to before.
export
preludeStandaloneShadows : List Decl ->
  List Decl ->
  List (String, String, Option Loc)
preludeStandaloneShadows prelude prog =
  preludeStandaloneShadowsWith (preludeStandaloneSet prelude) prog

-- The prelude operand, hoisted: a caller folding over MANY modules against ONE
-- prelude (`foldModuleTc`) builds this once instead of rescanning the prelude
-- per module.  Only a function the prelude exports is in scope to be shadowed.
export
preludeStandaloneSet : List Decl -> OrdMap Unit
preludeStandaloneSet prelude =
  let exported = omFromNames (directIn nsValues prelude) omEmpty
  omFromNames
    (filter (n => omHasKey n exported) (preludePlainFnNames prelude))
    omEmpty

export
preludeStandaloneShadowsWith : OrdMap Unit ->
  List Decl ->
  List (String, String, Option Loc)
preludeStandaloneShadowsWith _ [] = []
preludeStandaloneShadowsWith pool ((DInterface { name, methods, ... }) :: rest) =
  shadowedMethodsOf pool name methods ++ preludeStandaloneShadowsWith pool rest
preludeStandaloneShadowsWith pool ((DAttrib _ d) :: rest) =
  preludeStandaloneShadowsWith pool [d]
    ++ preludeStandaloneShadowsWith pool rest
preludeStandaloneShadowsWith pool (_ :: rest) =
  preludeStandaloneShadowsWith pool rest

shadowedMethodsOf : OrdMap Unit ->
  String ->
  List IfaceMethod ->
  List (String, String, Option Loc)
shadowedMethodsOf pool iface methods = go methods
  where
    go [] = []
    go ((IfaceMethod n _ _ mloc) :: rest)
      | omHasKey n pool = (iface, n, mloc) :: go rest
      | otherwise = go rest

-- A prelude plain fn is *droppable* only if no OTHER prelude decl references it
-- (dropping one the prelude uses internally — e.g. `clamp`, used in a core prop —
-- would silently rebind those uses).  droppable = plain fns − externally-referenced.
droppablePreludeFns : List Decl -> List String
droppablePreludeFns prelude =
  keepNotIn (externalRefs prelude) (preludePlainFnNames prelude)

externalRefs : List Decl -> List String
externalRefs prelude = flatMap declExternalRefs prelude

declExternalRefs : Decl -> List String
declExternalRefs d = keepNotIn (declDefines d) (declRefs d)

declDefines : Decl -> List String
declDefines (DFunDef _ n _ _ _ _) = [n]
declDefines (DImpl { methods, ... }) = map implMethodNameOf methods
declDefines (DInterface { methods, ... }) = map ifaceMethodName methods
declDefines _ = []

implMethodNameOf : ImplMethod -> String
implMethodNameOf (ImplMethod n _ _) = n

export
declRefs : Decl -> List String
declRefs d = collectEach collectVars (declBodies d) []

export
declBodies : Decl -> List Expr
declBodies (DFunDef _ _ _ body _ _) = [body]
declBodies (DImpl { methods, ... }) = map implMethodBody methods
declBodies (DInterface { methods, ... }) = flatMap ifaceMethodBodies methods
declBodies (DProp _ _ _ _ body) = [body]
declBodies (DTest _ _ _ body) = [body]
-- OBS5: a `@attr…`-wrapped decl carries its body in the INNER decl; without this
-- arm declRefs of e.g. `@inline f = … helper …` is [] → a helper referenced ONLY
-- through an attributed function would be DCE'd (unbound-variable miscompile).
declBodies (DAttrib _ d) = declBodies d
-- OBS5: a top-level `let rec … with …` group's clause bodies carry references;
-- DCE keeps the group whole (non-DFunDef) but must still seed reachability from
-- its refs, or a binding used ONLY inside a top-level let-group is dropped.
declBodies (DLetGroup _ binds) = flatMap letBindBodies binds
declBodies _ = []

letBindBodies : LetBind -> List Expr
letBindBodies (LetBind _ clauses _ _) = map funClauseBody clauses

funClauseBody : FunClause -> Expr
funClauseBody (FunClause _ body) = body

implMethodBody : ImplMethod -> Expr
implMethodBody (ImplMethod _ _ body) = body

ifaceMethodBodies : IfaceMethod -> List Expr
ifaceMethodBodies (IfaceMethod _ _ (Some (MethodDefault clauses)) _) =
  map funClauseBody clauses
ifaceMethodBodies (IfaceMethod _ _ None _) = []

-- All referenced names (EVar/EMethodRef/EDictApp) in an expr tree, left to
-- right, ahead of [acc]: a long operator chain costs one cons a name.
collectVars : Expr -> List String -> List String
collectVars (EVar x) acc = x :: acc
collectVars (EMethodRef x) acc = x :: acc
collectVars (EDictApp x) acc = x :: acc
collectVars (EApp a b) acc = collectVars a (collectVars b acc)
collectVars (ELam _ b) acc = collectVars b acc
collectVars (ELet _ _ _ e1 e2) acc = collectVars e1 (collectVars e2 acc)
collectVars (ELetGroup bs e2) acc =
  collectEach letBindVars bs (collectVars e2 acc)
collectVars (EMatch e0 arms) acc = collectVars e0 (collectEach armVars arms acc)
collectVars (EIf c t el) acc =
  collectVars c (collectVars t (collectVars el acc))
collectVars (EBinOp _ a b _) acc = collectVars a (collectVars b acc)
collectVars (EUnOp _ a _) acc = collectVars a acc
-- The operator name IS a reference: a backtick infix `a `divide` b` names the
-- plain top-level function divide (marker leaves it EInfix when divide is
-- neither a method nor a constrained fn), so DCE must see divide as reachable
-- or it drops the def and the emitter hits `unbound variable 'divide'`. Built-in
-- operator symbols (`+`/`==`) never name a DFunDef, so adding them is inert.
collectVars (EInfix op a b) acc = op :: collectVars a (collectVars b acc)
collectVars (EFieldAccess e0 _ _) acc = collectVars e0 acc
collectVars (ERecordCreate _ _ fs) acc = collectEach fieldAssignVars fs acc
collectVars (ERecordUpdate e0 fs _) acc =
  collectVars e0 (collectEach fieldAssignVars fs acc)
collectVars (EVariantUpdate _ _ e0 fs) acc =
  collectVars e0 (collectEach fieldAssignVars fs acc)
collectVars (EArrayLit es) acc = collectEach collectVars es acc
collectVars (EListLit es) acc = collectEach collectVars es acc
collectVars (ETuple es) acc = collectEach collectVars es acc
collectVars (EIndex e0 i) acc = collectVars e0 (collectVars i acc)
collectVars (ERangeList lo hi _) acc = collectVars lo (collectVars hi acc)
collectVars (ERangeArray lo hi _) acc = collectVars lo (collectVars hi acc)
collectVars (ESlice e0 lo hi _) acc =
  collectVars e0 (collectVars lo (collectVars hi acc))
collectVars (EBlock stmts) acc = collectEach doStmtVars stmts acc
collectVars (EDo _ stmts) acc = collectEach doStmtVars stmts acc
collectVars (EAnnot e0 _) acc = collectVars e0 acc
collectVars (EStringInterp parts) acc = collectEach interpVars parts acc
collectVars (EGuards arms) acc = collectEach guardArmVars arms acc
collectVars (ESection (SecRight _ e0 _)) acc = collectVars e0 acc
collectVars (ESection (SecLeft e0 _ _)) acc = collectVars e0 acc
-- Post-typecheck elaborated reference nodes (EVarAt/EMethodAt/EDictAt all carry
-- the referenced name as their first field).  These never appear in marker's own
-- pre-elaboration input, so adding them is inert for marking — but it makes
-- collectVars a sound reference walk for POST-elaboration consumers (DCE runs on
-- the elaborated tree, where return-position methods are EMethodAt, constrained
-- fns EDictAt, and resolved vars EVarAt).  Missing one here would silently drop a
-- still-reachable binding.
collectVars (EVarAt x _) acc = x :: acc
collectVars (EMethodAt x _ _) acc = x :: acc
collectVars (EDictAt x _ _) acc = x :: acc
-- Remaining reference-bearing forms (for soundness as a DCE reference walk; some
-- are desugared away before the prelude reaches DCE, but the user program may
-- still carry them).  Missing one risks dropping a reachable binding.
collectVars (EHeadAnnot e0 _) acc = collectVars e0 acc
collectVars (EAsPat _ e0) acc = collectVars e0 acc
collectVars (EOrPat es) acc = collectEach collectVars es acc
collectVars (EMapLit _ kvs) acc = collectEach mapLitPairVars kvs acc
collectVars (ESetLit _ es) acc = collectEach collectVars es acc
collectVars (ELoc _ e) acc = collectVars e acc
collectVars (EDoOrigin _ e) acc = collectVars e acc
collectVars (ERef x _) acc = x :: acc
collectVars (ELit _ | ESection (SecBare _ _) | ENumLit _ _ _ | EWideLit _ _ _ _) acc =
  acc

-- The names [collect] adds for each of [xs], in order, ahead of [acc].
collectEach : (a -> List String -> List String) ->
  List a ->
  List String ->
  List String
collectEach collect xs acc = foldRight collect acc xs

letBindVars : LetBind -> List String -> List String
letBindVars (LetBind _ clauses _ _) acc = collectEach funClauseVars clauses acc

funClauseVars : FunClause -> List String -> List String
funClauseVars (FunClause _ body) acc = collectVars body acc

armVars : Arm -> List String -> List String
armVars (Arm _ gs body) acc = collectEach guardVars gs (collectVars body acc)

guardVars : Guard -> List String -> List String
guardVars (GBool e) acc = collectVars e acc
guardVars (GBind _ e) acc = collectVars e acc

guardArmVars : GuardArm -> List String -> List String
guardArmVars (GuardArm gs body) acc =
  collectEach guardVars gs (collectVars body acc)

fieldAssignVars : FieldAssign -> List String -> List String
fieldAssignVars (FieldAssign _ e) acc = collectVars e acc

doStmtVars : DoStmt -> List String -> List String
doStmtVars (DoExpr e) acc = collectVars e acc
doStmtVars (DoBind _ e) acc = collectVars e acc
doStmtVars (DoLet _ _ _ e _) acc = collectVars e acc
doStmtVars (DoAssign _ e) acc = collectVars e acc

interpVars : InterpPart -> List String -> List String
interpVars (InterpStr _) acc = acc
interpVars (InterpExpr e) acc = collectVars e acc

mapLitPairVars : (Expr, Expr) -> List String -> List String
mapLitPairVars (k, v) acc = collectVars k (collectVars v acc)

-- ── Local-binder collection ───────────────────────────────────────────────
-- Every name bound by a *local* pattern anywhere in the program: clause/lambda
-- params, let/match/do/comprehension/guard binders.  A prelude-method name in
-- this set is rebound locally somewhere, so shadowRename's plain substitution
-- would mis-capture it (rename the top-level def + reference but NOT the local
-- binder → the body reference points at the renamed top-level def instead of the
-- in-scope local).  Excluding such names from the rename set leaves lexical scope
-- to resolve them, exactly as the OCaml oracle does.

-- Names bound by local patterns *within* an expression tree.
localBoundExpr : Expr -> List String
localBoundExpr (ELam ps b) = flatMap patBindings ps ++ localBoundExpr b
localBoundExpr (ELet _ _ p e1 e2) =
  patBindings p ++ localBoundExpr e1 ++ localBoundExpr e2
localBoundExpr (ELetGroup bs e2) = flatMap letBindBound bs ++ localBoundExpr e2
localBoundExpr (EMatch e0 arms) = localBoundExpr e0 ++ flatMap armBound arms
localBoundExpr (EApp a b) = localBoundExpr a ++ localBoundExpr b
localBoundExpr (EIf c t el) =
  localBoundExpr c ++ localBoundExpr t ++ localBoundExpr el
localBoundExpr (EBinOp _ a b _) = localBoundExpr a ++ localBoundExpr b
localBoundExpr (EUnOp _ a _) = localBoundExpr a
localBoundExpr (EInfix _ a b) = localBoundExpr a ++ localBoundExpr b
localBoundExpr (EFieldAccess e0 _ _) = localBoundExpr e0
localBoundExpr (ERecordCreate _ _ fs) = flatMap fieldAssignBound fs
localBoundExpr (ERecordUpdate e0 fs _) =
  localBoundExpr e0 ++ flatMap fieldAssignBound fs
localBoundExpr (EVariantUpdate _ _ e0 fs) =
  localBoundExpr e0 ++ flatMap fieldAssignBound fs
localBoundExpr (EArrayLit es) = flatMap localBoundExpr es
localBoundExpr (EListLit es) = flatMap localBoundExpr es
localBoundExpr (ETuple es) = flatMap localBoundExpr es
localBoundExpr (EIndex e0 i) = localBoundExpr e0 ++ localBoundExpr i
localBoundExpr (ERangeList lo hi _) = localBoundExpr lo ++ localBoundExpr hi
localBoundExpr (ERangeArray lo hi _) = localBoundExpr lo ++ localBoundExpr hi
localBoundExpr (ESlice e0 lo hi _) =
  localBoundExpr e0 ++ localBoundExpr lo ++ localBoundExpr hi
localBoundExpr (EBlock stmts) = flatMap doStmtBound stmts
localBoundExpr (EDo _ stmts) = flatMap doStmtBound stmts
localBoundExpr (EAnnot e0 _) = localBoundExpr e0
localBoundExpr (EStringInterp parts) = flatMap interpBound parts
localBoundExpr (EGuards arms) = flatMap guardArmBound arms
localBoundExpr (ESection (SecRight _ e0 _)) = localBoundExpr e0
localBoundExpr (ESection (SecLeft e0 _ _)) = localBoundExpr e0
localBoundExpr (EHeadAnnot e0 _) = localBoundExpr e0
localBoundExpr (EAsPat _ e0) = localBoundExpr e0
localBoundExpr (EOrPat es) = flatMap localBoundExpr es
localBoundExpr (EMapLit _ kvs) = flatMap mapLitPairBound kvs
localBoundExpr (ESetLit _ es) = flatMap localBoundExpr es
localBoundExpr (ELoc _ e) = localBoundExpr e
localBoundExpr (EDoOrigin _ e) = localBoundExpr e
localBoundExpr (ELit _ | EVar _ | ESection (SecBare _ _) | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  []

letBindBound : LetBind -> List String
letBindBound (LetBind _ clauses _ _) = flatMap funClauseBound clauses

funClauseBound : FunClause -> List String
funClauseBound (FunClause ps body) =
  flatMap patBindings ps ++ localBoundExpr body

armBound : Arm -> List String
armBound (Arm p gs body) =
  patBindings p ++ flatMap guardBound gs ++ localBoundExpr body

guardBound : Guard -> List String
guardBound (GBool e) = localBoundExpr e
guardBound (GBind p e) = patBindings p ++ localBoundExpr e

guardArmBound : GuardArm -> List String
guardArmBound (GuardArm gs body) = flatMap guardBound gs ++ localBoundExpr body

fieldAssignBound : FieldAssign -> List String
fieldAssignBound (FieldAssign _ e) = localBoundExpr e

doStmtBound : DoStmt -> List String
doStmtBound (DoExpr e) = localBoundExpr e
doStmtBound (DoBind p e) = patBindings p ++ localBoundExpr e
doStmtBound (DoLet _ _ p e _) = patBindings p ++ localBoundExpr e
doStmtBound (DoAssign _ e) = localBoundExpr e

interpBound : InterpPart -> List String
interpBound (InterpStr _) = []
interpBound (InterpExpr e) = localBoundExpr e

mapLitPairBound : (Expr, Expr) -> List String
mapLitPairBound (k, v) = localBoundExpr k ++ localBoundExpr v

-- Names bound by local patterns across a whole declaration: its own params
-- (DFunDef/DImpl method/DInterface default/DLetGroup clauses) plus every binder
-- in its body expressions.
declLocalBound : Decl -> List String
declLocalBound (DFunDef _ _ ps body _ _) =
  flatMap patBindings ps ++ localBoundExpr body
declLocalBound (DAttrib _ d) = declLocalBound d
declLocalBound (DLetGroup _ binds) = flatMap letBindBound binds
declLocalBound d = flatMap localBoundExpr (declBodies d)

export
localBoundNames : List Decl -> List String
localBoundNames prog = flatMap declLocalBound prog

-- Whether `name` is bound anywhere in `prog` by a local pattern or a local
-- function: the question `localBoundNames` answers as a list, asked without
-- building one.  Walks the same positions as `localBoundExpr`, plus the names of
-- let-bound functions, which `localBoundNames` leaves out.  The raw guard pass
-- asks it once per module that spells a guard `otherwise`, on the compiler's own
-- sources, so a short-circuiting walk with no intermediate lists is the cost.
export
bindsLocalName : String -> List Decl -> Bool
bindsLocalName name prog = anyList (declBindsLocal name) prog

declBindsLocal : String -> Decl -> Bool
declBindsLocal name (DFunDef _ _ ps body _ _) =
  patsBindName name ps || exprBindsLocal name body
declBindsLocal name (DAttrib _ d) = declBindsLocal name d
declBindsLocal name (DLetGroup _ binds) = anyList (letBindBinds name) binds
declBindsLocal name d = anyList (exprBindsLocal name) (declBodies d)

patsBindName : String -> List Pat -> Bool
patsBindName name ps = anyList (p => contains name (patBindings p)) ps

exprBindsLocal : String -> Expr -> Bool
exprBindsLocal name (ELam ps b) = patsBindName name ps || exprBindsLocal name b
exprBindsLocal name (ELet _ _ p e1 e2) =
  contains name (patBindings p)
    || exprBindsLocal name e1
    || exprBindsLocal name e2
exprBindsLocal name (ELetGroup bs e2) =
  anyList (letBindBinds name) bs || exprBindsLocal name e2
exprBindsLocal name (EMatch e0 arms) =
  exprBindsLocal name e0 || anyList (armBinds name) arms
exprBindsLocal name (EApp a b) = exprBindsLocal name a || exprBindsLocal name b
exprBindsLocal name (EIf c t el) =
  exprBindsLocal name c || exprBindsLocal name t || exprBindsLocal name el
exprBindsLocal name (EBinOp _ a b _) =
  exprBindsLocal name a || exprBindsLocal name b
exprBindsLocal name (EUnOp _ a _) = exprBindsLocal name a
exprBindsLocal name (EInfix _ a b) =
  exprBindsLocal name a || exprBindsLocal name b
exprBindsLocal name (EFieldAccess e0 _ _) = exprBindsLocal name e0
exprBindsLocal name (ERecordCreate _ _ fs) = anyList (fieldAssignBinds name) fs
exprBindsLocal name (ERecordUpdate e0 fs _) =
  exprBindsLocal name e0 || anyList (fieldAssignBinds name) fs
exprBindsLocal name (EVariantUpdate _ _ e0 fs) =
  exprBindsLocal name e0 || anyList (fieldAssignBinds name) fs
exprBindsLocal name (EArrayLit es) = anyList (exprBindsLocal name) es
exprBindsLocal name (EListLit es) = anyList (exprBindsLocal name) es
exprBindsLocal name (ETuple es) = anyList (exprBindsLocal name) es
exprBindsLocal name (EIndex e0 i) =
  exprBindsLocal name e0 || exprBindsLocal name i
exprBindsLocal name (ERangeList lo hi _) =
  exprBindsLocal name lo || exprBindsLocal name hi
exprBindsLocal name (ERangeArray lo hi _) =
  exprBindsLocal name lo || exprBindsLocal name hi
exprBindsLocal name (ESlice e0 lo hi _) =
  exprBindsLocal name e0 || exprBindsLocal name lo || exprBindsLocal name hi
exprBindsLocal name (EBlock stmts) = anyList (stmtBinds name) stmts
exprBindsLocal name (EDo _ stmts) = anyList (stmtBinds name) stmts
exprBindsLocal name (EAnnot e0 _) = exprBindsLocal name e0
exprBindsLocal name (EStringInterp parts) = anyList (interpBinds name) parts
exprBindsLocal name (EGuards arms) = anyList (guardArmBinds name) arms
exprBindsLocal name (ESection (SecRight _ e0 _)) = exprBindsLocal name e0
exprBindsLocal name (ESection (SecLeft e0 _ _)) = exprBindsLocal name e0
exprBindsLocal name (EHeadAnnot e0 _) = exprBindsLocal name e0
exprBindsLocal name (EAsPat _ e0) = exprBindsLocal name e0
exprBindsLocal name (EOrPat es) = anyList (exprBindsLocal name) es
exprBindsLocal name (EMapLit _ kvs) = anyList (mapLitPairBinds name) kvs
exprBindsLocal name (ESetLit _ es) = anyList (exprBindsLocal name) es
exprBindsLocal name (ELoc _ e) = exprBindsLocal name e
exprBindsLocal name (EDoOrigin _ e) = exprBindsLocal name e
exprBindsLocal _ (ELit _ | EVar _ | ESection (SecBare _ _) | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  False

letBindBinds : String -> LetBind -> Bool
letBindBinds name (LetBind bound clauses _ _) =
  bound == name || anyList (funClauseBinds name) clauses

funClauseBinds : String -> FunClause -> Bool
funClauseBinds name (FunClause ps body) =
  patsBindName name ps || exprBindsLocal name body

armBinds : String -> Arm -> Bool
armBinds name (Arm p gs body) =
  contains name (patBindings p)
    || anyList (guardBinds name) gs
    || exprBindsLocal name body

guardBinds : String -> Guard -> Bool
guardBinds name (GBool e) = exprBindsLocal name e
guardBinds name (GBind p e) =
  contains name (patBindings p) || exprBindsLocal name e

guardArmBinds : String -> GuardArm -> Bool
guardArmBinds name (GuardArm gs body) =
  anyList (guardBinds name) gs || exprBindsLocal name body

fieldAssignBinds : String -> FieldAssign -> Bool
fieldAssignBinds name (FieldAssign _ e) = exprBindsLocal name e

stmtBinds : String -> DoStmt -> Bool
stmtBinds name (DoExpr e) = exprBindsLocal name e
stmtBinds name (DoBind p e) =
  contains name (patBindings p) || exprBindsLocal name e
stmtBinds name (DoLet _ _ p e _) =
  contains name (patBindings p) || exprBindsLocal name e
stmtBinds name (DoAssign _ e) = exprBindsLocal name e

interpBinds : String -> InterpPart -> Bool
interpBinds _ (InterpStr _) = False
interpBinds name (InterpExpr e) = exprBindsLocal name e

mapLitPairBinds : String -> (Expr, Expr) -> Bool
mapLitPairBinds name (k, v) = exprBindsLocal name k || exprBindsLocal name v

-- ── Top-level entry ───────────────────────────────────────────────────────
-- `preludeProg` is the desugared prelude (core.mdk); `prog` the desugared
-- target.  shadow_rename (78b) first, then mark against the union of prelude +
-- (renamed) target names, with the 78a constrained-set adjustment.
-- Mark `prog` given the prelude-derived name sets already computed.  Splitting
-- this out lets a batch caller compute the prelude sets ONCE (via markerFor) and
-- reuse them across many target files instead of rescanning the prelude per file.
markWith : List String -> List String -> List String -> List Decl -> List Decl
markWith preludeMethods preludeDroppable preludeConstrained prog =
  let prog2 = shadowRename preludeMethods prog
  let methods = preludeMethods ++ interfaceMethodNames prog2
  let methodSet = omFromNames methods omEmpty
  let shadowed = keepIn preludeDroppable (userValueNames prog2)
  let userConstrained = constrainedFnNames prog2
  let toRemove = keepNotIn userConstrained shadowed
  let constrained = keepNotIn toRemove (preludeConstrained ++ userConstrained)
  let constrainedSet = omFromNames constrained omEmpty
  markProgram methodSet constrainedSet prog2

export
markWithPrelude : List Decl -> List Decl -> List Decl
markWithPrelude preludeProg prog =
  markWith
    (interfaceMethodNames preludeProg)
    (droppablePreludeFns preludeProg)
    (constrainedFnNames preludeProg)
    prog

-- Curried marker: scans the (fixed) prelude ONCE and returns a closure that
-- marks each target file.  A batch harness that marks many files against one
-- prelude should `let mark = markerFor preludeProg` once and call `mark` per
-- file — the prelude scans (interfaceMethodNames/droppablePreludeFns/
-- constrainedFnNames) then happen once instead of per file.
export
markerFor : List Decl -> List Decl -> List Decl
markerFor preludeProg =
  let preludeMethods = interfaceMethodNames preludeProg
  let preludeDroppable = droppablePreludeFns preludeProg
  let preludeConstrained = constrainedFnNames preludeProg
  prog => markWith preludeMethods preludeDroppable preludeConstrained prog
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "ifaceMethodName" false) (mem "patBindings" false) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Route" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Loc" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapExpr" false) (mem "mapDecl" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false))))
(DTypeSig false "interfaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "interfaceMethodNames" ((PList)) (EListLit))
(DFunDef false "interfaceMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EVar "methods")) (EApp (EVar "interfaceMethodNames") (EVar "rest"))))
(DFunDef false "interfaceMethodNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "interfaceMethodNames") (EVar "rest")))
(DTypeSig false "constrainedFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrainedFnNames" ((PList)) (EListLit))
(DFunDef false "constrainedFnNames" ((PCons (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "constrainedAdd") (EVar "name")) (EVar "ty")) (EApp (EVar "constrainedFnNames") (EVar "rest"))))
(DFunDef false "constrainedFnNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "constrainedFnNames") (EVar "rest")))
(DTypeSig false "constrainedAdd" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "constrainedAdd" ((PVar "name") (PCon "TyConstrained" PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "name") (EVar "acc")))
(DFunDef false "constrainedAdd" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "markNode" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "markNode" ((PVar "methods") (PVar "constrained") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "markVar") (EVar "methods")) (EVar "constrained")) (EVar "x")))
(DFunDef false "markNode" ((PVar "methods") (PVar "constrained") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EApp (EVar "markInfix") (EVar "methods")) (EVar "constrained")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "markNode" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "markVar" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Expr")))))
(DFunDef false "markVar" ((PVar "methods") (PVar "constrained") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "methods")) (EApp (EVar "EMethodRef") (EVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "constrained")) (EApp (EVar "EDictApp") (EVar "x")) (EIf (EVar "otherwise") (EApp (EVar "EVar") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "markInfix" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))))
(DFunDef false "markInfix" ((PVar "methods") (PVar "constrained") (PVar "op") (PVar "l") (PVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "op")) (EVar "methods")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EMethodRef") (EVar "op"))) (EVar "l"))) (EVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "op")) (EVar "constrained")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EDictApp") (EVar "op"))) (EVar "l"))) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "markProgram" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "markProgram" ((PVar "methods") (PVar "constrained") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "markDecl") (EVar "methods")) (EVar "constrained"))) (EVar "prog")))
(DTypeSig false "markDecl" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "markDecl" ((PVar "methods") (PVar "constrained") (PVar "d")) (EApp (EApp (EVar "mapDecl") (EApp (EApp (EVar "markNode") (EVar "methods")) (EVar "constrained"))) (EVar "d")))
(DTypeSig false "shadowRename" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "shadowRename" ((PVar "preludeMethods") (PVar "prog")) (EApp (EApp (EVar "applyRenames") (EApp (EApp (EVar "shadowRenames") (EVar "preludeMethods")) (EVar "prog"))) (EVar "prog")))
(DTypeSig false "shadowRenames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "shadowRenames" ((PVar "preludeMethods") (PVar "prog")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "localBoundNames") (EVar "prog"))) (EApp (EApp (EVar "keepIn") (EVar "preludeMethods")) (EApp (EVar "userValueNames") (EVar "prog")))))
(DTypeSig false "userValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "userValueNames" ((PList)) (EListLit))
(DFunDef false "userValueNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "userValueNames") (EVar "rest")))
(DTypeSig false "keepIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepIn" (PWild (PList)) (EListLit))
(DFunDef false "keepIn" ((PVar "pool") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "pool")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "keepIn") (EVar "pool")) (EVar "xs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keepIn") (EVar "pool")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "applyRenames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "applyRenames" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "applyRenames" ((PVar "renames") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EVar "renameDecl") (EVar "renames"))) (EVar "prog")))
(DTypeSig false "renameDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "renameDecl" ((PVar "renames") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "n"))) (EVar "ps")) (EApp (EApp (EVar "mapExpr") (EApp (EVar "renameVar") (EVar "renames"))) (EVar "body"))) (EVar "site")) (EVar "bid")))
(DFunDef false "renameDecl" ((PVar "renames") (PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "pub")) (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "n"))) (EVar "t")) (EVar "site")))
(DFunDef false "renameDecl" ((PVar "renames") (PVar "d")) (EApp (EApp (EVar "mapDecl") (EApp (EVar "renameVar") (EVar "renames"))) (EVar "d")))
(DTypeSig false "renameVar" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "renameVar" ((PVar "renames") (PCon "EVar" (PVar "x"))) (EApp (EVar "EVar") (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "x"))))
(DFunDef false "renameVar" ((PVar "renames") (PCon "EMethodRef" (PVar "x"))) (EApp (EVar "EMethodRef") (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "x"))))
(DFunDef false "renameVar" ((PVar "renames") (PCon "EDictApp" (PVar "x"))) (EApp (EVar "EDictApp") (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "x"))))
(DFunDef false "renameVar" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "subName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "subName" ((PVar "renames") (PVar "x")) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "renames")) (EBinOp "++" (EVar "x") (ELit (LString "#shadow"))) (EIf (EVar "otherwise") (EVar "x") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludePlainFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludePlainFnNames" ((PVar "prelude")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "interfaceMethodNames") (EVar "prelude"))) (EApp (EVar "allFunDefNames") (EVar "prelude"))))
(DTypeSig false "allFunDefNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allFunDefNames" ((PList)) (EListLit))
(DFunDef false "allFunDefNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "allFunDefNames") (EVar "rest"))))
(DFunDef false "allFunDefNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "allFunDefNames") (EVar "rest")))
(DTypeSig false "keepNotIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepNotIn" (PWild (PList)) (EListLit))
(DFunDef false "keepNotIn" ((PVar "pool") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "pool")) (EApp (EApp (EVar "keepNotIn") (EVar "pool")) (EVar "xs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "keepNotIn") (EVar "pool")) (EVar "xs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "preludeStandaloneShadows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "preludeStandaloneShadows" ((PVar "prelude") (PVar "prog")) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EApp (EVar "preludeStandaloneSet") (EVar "prelude"))) (EVar "prog")))
(DTypeSig true "preludeStandaloneSet" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "preludeStandaloneSet" ((PVar "prelude")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "prelude"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "exported")))) (EApp (EVar "preludePlainFnNames") (EVar "prelude")))) (EVar "omEmpty")))))
(DTypeSig true "preludeStandaloneShadowsWith" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "preludeStandaloneShadowsWith" (PWild (PList)) (EListLit))
(DFunDef false "preludeStandaloneShadowsWith" ((PVar "pool") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "shadowedMethodsOf") (EVar "pool")) (EVar "name")) (EVar "methods")) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EVar "rest"))))
(DFunDef false "preludeStandaloneShadowsWith" ((PVar "pool") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EListLit (EVar "d"))) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EVar "rest"))))
(DFunDef false "preludeStandaloneShadowsWith" ((PVar "pool") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EVar "rest")))
(DTypeSig false "shadowedMethodsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "shadowedMethodsOf" ((PVar "pool") (PVar "iface") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "IfaceMethod" (PVar "n") PWild PWild (PVar "mloc")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "pool")) (EBinOp "::" (ETuple (EVar "iface") (EVar "n") (EVar "mloc")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "methods"))))
(DTypeSig false "droppablePreludeFns" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "droppablePreludeFns" ((PVar "prelude")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "externalRefs") (EVar "prelude"))) (EApp (EVar "preludePlainFnNames") (EVar "prelude"))))
(DTypeSig false "externalRefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "externalRefs" ((PVar "prelude")) (EApp (EApp (EVar "flatMap") (EVar "declExternalRefs")) (EVar "prelude")))
(DTypeSig false "declExternalRefs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declExternalRefs" ((PVar "d")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "declDefines") (EVar "d"))) (EApp (EVar "declRefs") (EVar "d"))))
(DTypeSig false "declDefines" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declDefines" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "declDefines" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "implMethodNameOf")) (EVar "methods")))
(DFunDef false "declDefines" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EVar "methods")))
(DFunDef false "declDefines" (PWild) (EListLit))
(DTypeSig false "implMethodNameOf" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodNameOf" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig true "declRefs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declRefs" ((PVar "d")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EApp (EVar "declBodies") (EVar "d"))) (EListLit)))
(DTypeSig true "declBodies" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "declBodies" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EListLit (EVar "body")))
(DFunDef false "declBodies" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "implMethodBody")) (EVar "methods")))
(DFunDef false "declBodies" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodBodies")) (EVar "methods")))
(DFunDef false "declBodies" ((PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EListLit (EVar "body")))
(DFunDef false "declBodies" ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EListLit (EVar "body")))
(DFunDef false "declBodies" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBodies") (EVar "d")))
(DFunDef false "declBodies" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "flatMap") (EVar "letBindBodies")) (EVar "binds")))
(DFunDef false "declBodies" (PWild) (EListLit))
(DTypeSig false "letBindBodies" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "letBindBodies" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "map") (EVar "funClauseBody")) (EVar "clauses")))
(DTypeSig false "funClauseBody" (TyFun (TyCon "FunClause") (TyCon "Expr")))
(DFunDef false "funClauseBody" ((PCon "FunClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "implMethodBody" (TyFun (TyCon "ImplMethod") (TyCon "Expr")))
(DFunDef false "implMethodBody" ((PCon "ImplMethod" PWild PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "ifaceMethodBodies" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "ifaceMethodBodies" ((PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "map") (EVar "funClauseBody")) (EVar "clauses")))
(DFunDef false "ifaceMethodBodies" ((PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DTypeSig false "collectVars" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "collectVars" ((PCon "EVar" (PVar "x")) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EMethodRef" (PVar "x")) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDictApp" (PVar "x")) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "a")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ELam" PWild (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e1")) (EApp (EApp (EVar "collectVars") (EVar "e2")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ELetGroup" (PVar "bs") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "letBindVars")) (EVar "bs")) (EApp (EApp (EVar "collectVars") (EVar "e2")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EApp (EVar "collectEach") (EVar "armVars")) (EVar "arms")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "c")) (EApp (EApp (EVar "collectVars") (EVar "t")) (EApp (EApp (EVar "collectVars") (EVar "el")) (EVar "acc")))))
(DFunDef false "collectVars" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "a")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EUnOp" PWild (PVar "a") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "a")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EInfix" (PVar "op") (PVar "a") (PVar "b")) (PVar "acc")) (EBinOp "::" (EVar "op") (EApp (EApp (EVar "collectVars") (EVar "a")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc")))))
(DFunDef false "collectVars" ((PCon "EFieldAccess" (PVar "e0") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "fieldAssignVars")) (EVar "fs")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EApp (EVar "collectEach") (EVar "fieldAssignVars")) (EVar "fs")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EApp (EVar "collectEach") (EVar "fieldAssignVars")) (EVar "fs")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EIndex" (PVar "e0") (PVar "i")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EVar "collectVars") (EVar "i")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ERangeList" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "lo")) (EApp (EApp (EVar "collectVars") (EVar "hi")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "lo")) (EApp (EApp (EVar "collectVars") (EVar "hi")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EVar "collectVars") (EVar "lo")) (EApp (EApp (EVar "collectVars") (EVar "hi")) (EVar "acc")))))
(DFunDef false "collectVars" ((PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "doStmtVars")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "doStmtVars")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "interpVars")) (EVar "parts")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "guardArmVars")) (EVar "arms")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild)) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild)) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EVarAt" (PVar "x") PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EMethodAt" (PVar "x") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDictAt" (PVar "x") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "mapLitPairVars")) (EVar "kvs")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ELoc" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDoOrigin" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ERef" (PVar "x") PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((POr (PCon "ELit" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "collectEach" (TyFun (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "collectEach" ((PVar "collect") (PVar "xs") (PVar "acc")) (EApp (EApp (EApp (EVar "foldRight") (EVar "collect")) (EVar "acc")) (EVar "xs")))
(DTypeSig false "letBindVars" (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "letBindVars" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "funClauseVars")) (EVar "clauses")) (EVar "acc")))
(DTypeSig false "funClauseVars" (TyFun (TyCon "FunClause") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "funClauseVars" ((PCon "FunClause" PWild (PVar "body")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "body")) (EVar "acc")))
(DTypeSig false "armVars" (TyFun (TyCon "Arm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "armVars" ((PCon "Arm" PWild (PVar "gs") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "guardVars")) (EVar "gs")) (EApp (EApp (EVar "collectVars") (EVar "body")) (EVar "acc"))))
(DTypeSig false "guardVars" (TyFun (TyCon "Guard") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "guardVars" ((PCon "GBool" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "guardVars" ((PCon "GBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "guardArmVars" (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "guardArmVars" ((PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "guardVars")) (EVar "gs")) (EApp (EApp (EVar "collectVars") (EVar "body")) (EVar "acc"))))
(DTypeSig false "fieldAssignVars" (TyFun (TyCon "FieldAssign") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldAssignVars" ((PCon "FieldAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "doStmtVars" (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "doStmtVars" ((PCon "DoExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "doStmtVars" ((PCon "DoBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "doStmtVars" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "doStmtVars" ((PCon "DoAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "interpVars" (TyFun (TyCon "InterpPart") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "interpVars" ((PCon "InterpStr" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "interpVars" ((PCon "InterpExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "mapLitPairVars" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mapLitPairVars" ((PTuple (PVar "k") (PVar "v")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "k")) (EApp (EApp (EVar "collectVars") (EVar "v")) (EVar "acc"))))
(DTypeSig false "localBoundExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localBoundExpr" ((PCon "ELam" (PVar "ps") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "patBindings")) (EVar "ps")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "ELet" PWild PWild (PVar "p") (PVar "e1") (PVar "e2"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e1"))) (EApp (EVar "localBoundExpr") (EVar "e2"))))
(DFunDef false "localBoundExpr" ((PCon "ELetGroup" (PVar "bs") (PVar "e2"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "letBindBound")) (EVar "bs")) (EApp (EVar "localBoundExpr") (EVar "e2"))))
(DFunDef false "localBoundExpr" ((PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EApp (EVar "flatMap") (EVar "armBound")) (EVar "arms"))))
(DFunDef false "localBoundExpr" ((PCon "EApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "a")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "c")) (EApp (EVar "localBoundExpr") (EVar "t"))) (EApp (EVar "localBoundExpr") (EVar "el"))))
(DFunDef false "localBoundExpr" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "a")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "localBoundExpr") (EVar "a")))
(DFunDef false "localBoundExpr" ((PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "a")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "EFieldAccess" (PVar "e0") PWild PWild)) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignBound")) (EVar "fs")))
(DFunDef false "localBoundExpr" ((PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignBound")) (EVar "fs"))))
(DFunDef false "localBoundExpr" ((PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignBound")) (EVar "fs"))))
(DFunDef false "localBoundExpr" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EVar "localBoundExpr") (EVar "i"))))
(DFunDef false "localBoundExpr" ((PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "lo")) (EApp (EVar "localBoundExpr") (EVar "hi"))))
(DFunDef false "localBoundExpr" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "lo")) (EApp (EVar "localBoundExpr") (EVar "hi"))))
(DFunDef false "localBoundExpr" ((PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EVar "localBoundExpr") (EVar "lo"))) (EApp (EVar "localBoundExpr") (EVar "hi"))))
(DFunDef false "localBoundExpr" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "doStmtBound")) (EVar "stmts")))
(DFunDef false "localBoundExpr" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "doStmtBound")) (EVar "stmts")))
(DFunDef false "localBoundExpr" ((PCon "EAnnot" (PVar "e0") PWild)) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "flatMap") (EVar "interpBound")) (EVar "parts")))
(DFunDef false "localBoundExpr" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EVar "guardArmBound")) (EVar "arms")))
(DFunDef false "localBoundExpr" ((PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild))) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild))) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EHeadAnnot" (PVar "e0") PWild)) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EAsPat" PWild (PVar "e0"))) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EVar "flatMap") (EVar "mapLitPairBound")) (EVar "kvs")))
(DFunDef false "localBoundExpr" ((PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "localBoundExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "localBoundExpr" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "letBindBound" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "letBindBound" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "funClauseBound")) (EVar "clauses")))
(DTypeSig false "funClauseBound" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "funClauseBound" ((PCon "FunClause" (PVar "ps") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "patBindings")) (EVar "ps")) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DTypeSig false "armBound" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBound" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EApp (EVar "flatMap") (EVar "guardBound")) (EVar "gs"))) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DTypeSig false "guardBound" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBound" ((PCon "GBool" (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "guardBound" ((PCon "GBind" (PVar "p") (PVar "e"))) (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e"))))
(DTypeSig false "guardArmBound" (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardArmBound" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBound")) (EVar "gs")) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DTypeSig false "fieldAssignBound" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldAssignBound" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DTypeSig false "doStmtBound" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doStmtBound" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "doStmtBound" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e"))))
(DFunDef false "doStmtBound" ((PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e"))))
(DFunDef false "doStmtBound" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DTypeSig false "interpBound" (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "interpBound" ((PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "interpBound" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DTypeSig false "mapLitPairBound" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "mapLitPairBound" ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "k")) (EApp (EVar "localBoundExpr") (EVar "v"))))
(DTypeSig false "declLocalBound" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declLocalBound" ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "patBindings")) (EVar "ps")) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DFunDef false "declLocalBound" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declLocalBound") (EVar "d")))
(DFunDef false "declLocalBound" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "flatMap") (EVar "letBindBound")) (EVar "binds")))
(DFunDef false "declLocalBound" ((PVar "d")) (EApp (EApp (EVar "flatMap") (EVar "localBoundExpr")) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig true "localBoundNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localBoundNames" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "declLocalBound")) (EVar "prog")))
(DTypeSig true "bindsLocalName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "bindsLocalName" ((PVar "name") (PVar "prog")) (EApp (EApp (EVar "anyList") (EApp (EVar "declBindsLocal") (EVar "name"))) (EVar "prog")))
(DTypeSig false "declBindsLocal" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declBindsLocal" ((PVar "name") (PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "patsBindName") (EVar "name")) (EVar "ps")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DFunDef false "declBindsLocal" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declBindsLocal") (EVar "name")) (EVar "d")))
(DFunDef false "declBindsLocal" ((PVar "name") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "anyList") (EApp (EVar "letBindBinds") (EVar "name"))) (EVar "binds")))
(DFunDef false "declBindsLocal" ((PVar "name") (PVar "d")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "patsBindName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))
(DFunDef false "patsBindName" ((PVar "name") (PVar "ps")) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))))) (EVar "ps")))
(DTypeSig false "exprBindsLocal" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELam" (PVar "ps") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "patsBindName") (EVar "name")) (EVar "ps")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELet" PWild PWild (PVar "p") (PVar "e1") (PVar "e2"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e1"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e2"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELetGroup" (PVar "bs") (PVar "e2"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "letBindBinds") (EVar "name"))) (EVar "bs")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e2"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "anyList") (EApp (EVar "armBinds") (EVar "name"))) (EVar "arms"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EApp" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "c")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "t"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "el"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EFieldAccess" (PVar "e0") PWild PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldAssignBinds") (EVar "name"))) (EVar "fs")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldAssignBinds") (EVar "name"))) (EVar "fs"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldAssignBinds") (EVar "name"))) (EVar "fs"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "i"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "lo")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "hi"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "lo")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "hi"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "lo"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "hi"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "stmtBinds") (EVar "name"))) (EVar "stmts")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "stmtBinds") (EVar "name"))) (EVar "stmts")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EAnnot" (PVar "e0") PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "interpBinds") (EVar "name"))) (EVar "parts")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "anyList") (EApp (EVar "guardArmBinds") (EVar "name"))) (EVar "arms")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EHeadAnnot" (PVar "e0") PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EAsPat" PWild (PVar "e0"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EVar "anyList") (EApp (EVar "mapLitPairBinds") (EVar "name"))) (EVar "kvs")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "exprBindsLocal" (PWild (POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "letBindBinds" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "Bool"))))
(DFunDef false "letBindBinds" ((PVar "name") (PCon "LetBind" (PVar "bound") (PVar "clauses") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "bound") (EVar "name")) (EApp (EApp (EVar "anyList") (EApp (EVar "funClauseBinds") (EVar "name"))) (EVar "clauses"))))
(DTypeSig false "funClauseBinds" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Bool"))))
(DFunDef false "funClauseBinds" ((PVar "name") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EBinOp "||" (EApp (EApp (EVar "patsBindName") (EVar "name")) (EVar "ps")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DTypeSig false "armBinds" (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyCon "Bool"))))
(DFunDef false "armBinds" ((PVar "name") (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "anyList") (EApp (EVar "guardBinds") (EVar "name"))) (EVar "gs"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DTypeSig false "guardBinds" (TyFun (TyCon "String") (TyFun (TyCon "Guard") (TyCon "Bool"))))
(DFunDef false "guardBinds" ((PVar "name") (PCon "GBool" (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "guardBinds" ((PVar "name") (PCon "GBind" (PVar "p") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e"))))
(DTypeSig false "guardArmBinds" (TyFun (TyCon "String") (TyFun (TyCon "GuardArm") (TyCon "Bool"))))
(DFunDef false "guardArmBinds" ((PVar "name") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "guardBinds") (EVar "name"))) (EVar "gs")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DTypeSig false "fieldAssignBinds" (TyFun (TyCon "String") (TyFun (TyCon "FieldAssign") (TyCon "Bool"))))
(DFunDef false "fieldAssignBinds" ((PVar "name") (PCon "FieldAssign" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DTypeSig false "stmtBinds" (TyFun (TyCon "String") (TyFun (TyCon "DoStmt") (TyCon "Bool"))))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoBind" (PVar "p") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e"))))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e"))))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoAssign" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DTypeSig false "interpBinds" (TyFun (TyCon "String") (TyFun (TyCon "InterpPart") (TyCon "Bool"))))
(DFunDef false "interpBinds" (PWild (PCon "InterpStr" PWild)) (EVar "False"))
(DFunDef false "interpBinds" ((PVar "name") (PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DTypeSig false "mapLitPairBinds" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "mapLitPairBinds" ((PVar "name") (PTuple (PVar "k") (PVar "v"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "k")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "v"))))
(DTypeSig false "markWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "markWith" ((PVar "preludeMethods") (PVar "preludeDroppable") (PVar "preludeConstrained") (PVar "prog")) (EBlock (DoLet false false (PVar "prog2") (EApp (EApp (EVar "shadowRename") (EVar "preludeMethods")) (EVar "prog"))) (DoLet false false (PVar "methods") (EBinOp "++" (EVar "preludeMethods") (EApp (EVar "interfaceMethodNames") (EVar "prog2")))) (DoLet false false (PVar "methodSet") (EApp (EApp (EVar "omFromNames") (EVar "methods")) (EVar "omEmpty"))) (DoLet false false (PVar "shadowed") (EApp (EApp (EVar "keepIn") (EVar "preludeDroppable")) (EApp (EVar "userValueNames") (EVar "prog2")))) (DoLet false false (PVar "userConstrained") (EApp (EVar "constrainedFnNames") (EVar "prog2"))) (DoLet false false (PVar "toRemove") (EApp (EApp (EVar "keepNotIn") (EVar "userConstrained")) (EVar "shadowed"))) (DoLet false false (PVar "constrained") (EApp (EApp (EVar "keepNotIn") (EVar "toRemove")) (EBinOp "++" (EVar "preludeConstrained") (EVar "userConstrained")))) (DoLet false false (PVar "constrainedSet") (EApp (EApp (EVar "omFromNames") (EVar "constrained")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "markProgram") (EVar "methodSet")) (EVar "constrainedSet")) (EVar "prog2")))))
(DTypeSig true "markWithPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "markWithPrelude" ((PVar "preludeProg") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "markWith") (EApp (EVar "interfaceMethodNames") (EVar "preludeProg"))) (EApp (EVar "droppablePreludeFns") (EVar "preludeProg"))) (EApp (EVar "constrainedFnNames") (EVar "preludeProg"))) (EVar "prog")))
(DTypeSig true "markerFor" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "markerFor" ((PVar "preludeProg")) (EBlock (DoLet false false (PVar "preludeMethods") (EApp (EVar "interfaceMethodNames") (EVar "preludeProg"))) (DoLet false false (PVar "preludeDroppable") (EApp (EVar "droppablePreludeFns") (EVar "preludeProg"))) (DoLet false false (PVar "preludeConstrained") (EApp (EVar "constrainedFnNames") (EVar "preludeProg"))) (DoExpr (ELam ((PVar "prog")) (EApp (EApp (EApp (EApp (EVar "markWith") (EVar "preludeMethods")) (EVar "preludeDroppable")) (EVar "preludeConstrained")) (EVar "prog"))))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "ifaceMethodName" false) (mem "patBindings" false) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Route" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Loc" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapExpr" false) (mem "mapDecl" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false))))
(DTypeSig false "interfaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "interfaceMethodNames" ((PList)) (EListLit))
(DFunDef false "interfaceMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EVar "methods")) (EApp (EVar "interfaceMethodNames") (EVar "rest"))))
(DFunDef false "interfaceMethodNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "interfaceMethodNames") (EVar "rest")))
(DTypeSig false "constrainedFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrainedFnNames" ((PList)) (EListLit))
(DFunDef false "constrainedFnNames" ((PCons (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "constrainedAdd") (EVar "name")) (EVar "ty")) (EApp (EVar "constrainedFnNames") (EVar "rest"))))
(DFunDef false "constrainedFnNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "constrainedFnNames") (EVar "rest")))
(DTypeSig false "constrainedAdd" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "constrainedAdd" ((PVar "name") (PCon "TyConstrained" PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "name") (EVar "acc")))
(DFunDef false "constrainedAdd" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "markNode" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "markNode" ((PVar "methods") (PVar "constrained") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "markVar") (EVar "methods")) (EVar "constrained")) (EVar "x")))
(DFunDef false "markNode" ((PVar "methods") (PVar "constrained") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EApp (EVar "markInfix") (EVar "methods")) (EVar "constrained")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "markNode" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "markVar" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Expr")))))
(DFunDef false "markVar" ((PVar "methods") (PVar "constrained") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "methods")) (EApp (EVar "EMethodRef") (EVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "constrained")) (EApp (EVar "EDictApp") (EVar "x")) (EIf (EVar "otherwise") (EApp (EVar "EVar") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "markInfix" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))))
(DFunDef false "markInfix" ((PVar "methods") (PVar "constrained") (PVar "op") (PVar "l") (PVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "op")) (EVar "methods")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EMethodRef") (EVar "op"))) (EVar "l"))) (EVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "op")) (EVar "constrained")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EDictApp") (EVar "op"))) (EVar "l"))) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "markProgram" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "markProgram" ((PVar "methods") (PVar "constrained") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "markDecl") (EVar "methods")) (EVar "constrained"))) (EVar "prog")))
(DTypeSig false "markDecl" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "markDecl" ((PVar "methods") (PVar "constrained") (PVar "d")) (EApp (EApp (EVar "mapDecl") (EApp (EApp (EVar "markNode") (EVar "methods")) (EVar "constrained"))) (EVar "d")))
(DTypeSig false "shadowRename" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "shadowRename" ((PVar "preludeMethods") (PVar "prog")) (EApp (EApp (EVar "applyRenames") (EApp (EApp (EVar "shadowRenames") (EVar "preludeMethods")) (EVar "prog"))) (EVar "prog")))
(DTypeSig false "shadowRenames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "shadowRenames" ((PVar "preludeMethods") (PVar "prog")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "localBoundNames") (EVar "prog"))) (EApp (EApp (EVar "keepIn") (EVar "preludeMethods")) (EApp (EVar "userValueNames") (EVar "prog")))))
(DTypeSig false "userValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "userValueNames" ((PList)) (EListLit))
(DFunDef false "userValueNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "userValueNames") (EVar "rest")))
(DTypeSig false "keepIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepIn" (PWild (PList)) (EListLit))
(DFunDef false "keepIn" ((PVar "pool") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "pool")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "keepIn") (EVar "pool")) (EVar "xs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keepIn") (EVar "pool")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "applyRenames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "applyRenames" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "applyRenames" ((PVar "renames") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameDecl") (EVar "renames"))) (EVar "prog")))
(DTypeSig false "renameDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "renameDecl" ((PVar "renames") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "n"))) (EVar "ps")) (EApp (EApp (EVar "mapExpr") (EApp (EVar "renameVar") (EVar "renames"))) (EVar "body"))) (EVar "site")) (EVar "bid")))
(DFunDef false "renameDecl" ((PVar "renames") (PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "pub")) (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "n"))) (EVar "t")) (EVar "site")))
(DFunDef false "renameDecl" ((PVar "renames") (PVar "d")) (EApp (EApp (EVar "mapDecl") (EApp (EVar "renameVar") (EVar "renames"))) (EVar "d")))
(DTypeSig false "renameVar" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "renameVar" ((PVar "renames") (PCon "EVar" (PVar "x"))) (EApp (EVar "EVar") (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "x"))))
(DFunDef false "renameVar" ((PVar "renames") (PCon "EMethodRef" (PVar "x"))) (EApp (EVar "EMethodRef") (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "x"))))
(DFunDef false "renameVar" ((PVar "renames") (PCon "EDictApp" (PVar "x"))) (EApp (EVar "EDictApp") (EApp (EApp (EVar "subName") (EVar "renames")) (EVar "x"))))
(DFunDef false "renameVar" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "subName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "subName" ((PVar "renames") (PVar "x")) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "renames")) (EBinOp "++" (EVar "x") (ELit (LString "#shadow"))) (EIf (EVar "otherwise") (EVar "x") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludePlainFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludePlainFnNames" ((PVar "prelude")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "interfaceMethodNames") (EVar "prelude"))) (EApp (EVar "allFunDefNames") (EVar "prelude"))))
(DTypeSig false "allFunDefNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allFunDefNames" ((PList)) (EListLit))
(DFunDef false "allFunDefNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "allFunDefNames") (EVar "rest"))))
(DFunDef false "allFunDefNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "allFunDefNames") (EVar "rest")))
(DTypeSig false "keepNotIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepNotIn" (PWild (PList)) (EListLit))
(DFunDef false "keepNotIn" ((PVar "pool") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EVar "pool")) (EApp (EApp (EVar "keepNotIn") (EVar "pool")) (EVar "xs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "keepNotIn") (EVar "pool")) (EVar "xs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "preludeStandaloneShadows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "preludeStandaloneShadows" ((PVar "prelude") (PVar "prog")) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EApp (EVar "preludeStandaloneSet") (EVar "prelude"))) (EVar "prog")))
(DTypeSig true "preludeStandaloneSet" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "preludeStandaloneSet" ((PVar "prelude")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "prelude"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "exported")))) (EApp (EVar "preludePlainFnNames") (EVar "prelude")))) (EVar "omEmpty")))))
(DTypeSig true "preludeStandaloneShadowsWith" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "preludeStandaloneShadowsWith" (PWild (PList)) (EListLit))
(DFunDef false "preludeStandaloneShadowsWith" ((PVar "pool") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "shadowedMethodsOf") (EVar "pool")) (EVar "name")) (EVar "methods")) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EVar "rest"))))
(DFunDef false "preludeStandaloneShadowsWith" ((PVar "pool") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EListLit (EVar "d"))) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EVar "rest"))))
(DFunDef false "preludeStandaloneShadowsWith" ((PVar "pool") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EVar "pool")) (EVar "rest")))
(DTypeSig false "shadowedMethodsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "shadowedMethodsOf" ((PVar "pool") (PVar "iface") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "IfaceMethod" (PVar "n") PWild PWild (PVar "mloc")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "pool")) (EBinOp "::" (ETuple (EVar "iface") (EVar "n") (EVar "mloc")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "methods"))))
(DTypeSig false "droppablePreludeFns" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "droppablePreludeFns" ((PVar "prelude")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "externalRefs") (EVar "prelude"))) (EApp (EVar "preludePlainFnNames") (EVar "prelude"))))
(DTypeSig false "externalRefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "externalRefs" ((PVar "prelude")) (EApp (EApp (EDictApp "flatMap") (EVar "declExternalRefs")) (EVar "prelude")))
(DTypeSig false "declExternalRefs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declExternalRefs" ((PVar "d")) (EApp (EApp (EVar "keepNotIn") (EApp (EVar "declDefines") (EVar "d"))) (EApp (EVar "declRefs") (EVar "d"))))
(DTypeSig false "declDefines" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declDefines" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "declDefines" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "implMethodNameOf")) (EVar "methods")))
(DFunDef false "declDefines" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EVar "methods")))
(DFunDef false "declDefines" (PWild) (EListLit))
(DTypeSig false "implMethodNameOf" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodNameOf" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig true "declRefs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declRefs" ((PVar "d")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EApp (EVar "declBodies") (EVar "d"))) (EListLit)))
(DTypeSig true "declBodies" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "declBodies" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EListLit (EVar "body")))
(DFunDef false "declBodies" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "implMethodBody")) (EVar "methods")))
(DFunDef false "declBodies" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodBodies")) (EVar "methods")))
(DFunDef false "declBodies" ((PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EListLit (EVar "body")))
(DFunDef false "declBodies" ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EListLit (EVar "body")))
(DFunDef false "declBodies" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBodies") (EVar "d")))
(DFunDef false "declBodies" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (EVar "letBindBodies")) (EVar "binds")))
(DFunDef false "declBodies" (PWild) (EListLit))
(DTypeSig false "letBindBodies" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "letBindBodies" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "funClauseBody")) (EVar "clauses")))
(DTypeSig false "funClauseBody" (TyFun (TyCon "FunClause") (TyCon "Expr")))
(DFunDef false "funClauseBody" ((PCon "FunClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "implMethodBody" (TyFun (TyCon "ImplMethod") (TyCon "Expr")))
(DFunDef false "implMethodBody" ((PCon "ImplMethod" PWild PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "ifaceMethodBodies" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "ifaceMethodBodies" ((PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EMethodRef "map") (EVar "funClauseBody")) (EVar "clauses")))
(DFunDef false "ifaceMethodBodies" ((PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DTypeSig false "collectVars" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "collectVars" ((PCon "EVar" (PVar "x")) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EMethodRef" (PVar "x")) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDictApp" (PVar "x")) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "a")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ELam" PWild (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e1")) (EApp (EApp (EVar "collectVars") (EVar "e2")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ELetGroup" (PVar "bs") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "letBindVars")) (EVar "bs")) (EApp (EApp (EVar "collectVars") (EVar "e2")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EApp (EVar "collectEach") (EVar "armVars")) (EVar "arms")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "c")) (EApp (EApp (EVar "collectVars") (EVar "t")) (EApp (EApp (EVar "collectVars") (EVar "el")) (EVar "acc")))))
(DFunDef false "collectVars" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "a")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EUnOp" PWild (PVar "a") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "a")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EInfix" (PVar "op") (PVar "a") (PVar "b")) (PVar "acc")) (EBinOp "::" (EVar "op") (EApp (EApp (EVar "collectVars") (EVar "a")) (EApp (EApp (EVar "collectVars") (EVar "b")) (EVar "acc")))))
(DFunDef false "collectVars" ((PCon "EFieldAccess" (PVar "e0") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "fieldAssignVars")) (EVar "fs")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EApp (EVar "collectEach") (EVar "fieldAssignVars")) (EVar "fs")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EApp (EVar "collectEach") (EVar "fieldAssignVars")) (EVar "fs")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EIndex" (PVar "e0") (PVar "i")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EVar "collectVars") (EVar "i")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ERangeList" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "lo")) (EApp (EApp (EVar "collectVars") (EVar "hi")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "lo")) (EApp (EApp (EVar "collectVars") (EVar "hi")) (EVar "acc"))))
(DFunDef false "collectVars" ((PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EApp (EApp (EVar "collectVars") (EVar "lo")) (EApp (EApp (EVar "collectVars") (EVar "hi")) (EVar "acc")))))
(DFunDef false "collectVars" ((PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "doStmtVars")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "doStmtVars")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "interpVars")) (EVar "parts")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "guardArmVars")) (EVar "arms")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild)) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild)) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EVarAt" (PVar "x") PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EMethodAt" (PVar "x") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDictAt" (PVar "x") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e0")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "mapLitPairVars")) (EVar "kvs")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "collectVars")) (EVar "es")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ELoc" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "EDoOrigin" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "collectVars" ((PCon "ERef" (PVar "x") PWild) (PVar "acc")) (EBinOp "::" (EVar "x") (EVar "acc")))
(DFunDef false "collectVars" ((POr (PCon "ELit" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "collectEach" (TyFun (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "collectEach" ((PVar "collect") (PVar "xs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "collect")) (EVar "acc")) (EVar "xs")))
(DTypeSig false "letBindVars" (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "letBindVars" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "funClauseVars")) (EVar "clauses")) (EVar "acc")))
(DTypeSig false "funClauseVars" (TyFun (TyCon "FunClause") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "funClauseVars" ((PCon "FunClause" PWild (PVar "body")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "body")) (EVar "acc")))
(DTypeSig false "armVars" (TyFun (TyCon "Arm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "armVars" ((PCon "Arm" PWild (PVar "gs") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "guardVars")) (EVar "gs")) (EApp (EApp (EVar "collectVars") (EVar "body")) (EVar "acc"))))
(DTypeSig false "guardVars" (TyFun (TyCon "Guard") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "guardVars" ((PCon "GBool" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "guardVars" ((PCon "GBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "guardArmVars" (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "guardArmVars" ((PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EVar "collectEach") (EVar "guardVars")) (EVar "gs")) (EApp (EApp (EVar "collectVars") (EVar "body")) (EVar "acc"))))
(DTypeSig false "fieldAssignVars" (TyFun (TyCon "FieldAssign") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldAssignVars" ((PCon "FieldAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "doStmtVars" (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "doStmtVars" ((PCon "DoExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "doStmtVars" ((PCon "DoBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "doStmtVars" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DFunDef false "doStmtVars" ((PCon "DoAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "interpVars" (TyFun (TyCon "InterpPart") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "interpVars" ((PCon "InterpStr" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "interpVars" ((PCon "InterpExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "e")) (EVar "acc")))
(DTypeSig false "mapLitPairVars" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mapLitPairVars" ((PTuple (PVar "k") (PVar "v")) (PVar "acc")) (EApp (EApp (EVar "collectVars") (EVar "k")) (EApp (EApp (EVar "collectVars") (EVar "v")) (EVar "acc"))))
(DTypeSig false "localBoundExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localBoundExpr" ((PCon "ELam" (PVar "ps") (PVar "b"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "patBindings")) (EVar "ps")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "ELet" PWild PWild (PVar "p") (PVar "e1") (PVar "e2"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e1"))) (EApp (EVar "localBoundExpr") (EVar "e2"))))
(DFunDef false "localBoundExpr" ((PCon "ELetGroup" (PVar "bs") (PVar "e2"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "letBindBound")) (EVar "bs")) (EApp (EVar "localBoundExpr") (EVar "e2"))))
(DFunDef false "localBoundExpr" ((PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EVar "armBound")) (EVar "arms"))))
(DFunDef false "localBoundExpr" ((PCon "EApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "a")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "c")) (EApp (EVar "localBoundExpr") (EVar "t"))) (EApp (EVar "localBoundExpr") (EVar "el"))))
(DFunDef false "localBoundExpr" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "a")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "localBoundExpr") (EVar "a")))
(DFunDef false "localBoundExpr" ((PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "a")) (EApp (EVar "localBoundExpr") (EVar "b"))))
(DFunDef false "localBoundExpr" ((PCon "EFieldAccess" (PVar "e0") PWild PWild)) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignBound")) (EVar "fs")))
(DFunDef false "localBoundExpr" ((PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignBound")) (EVar "fs"))))
(DFunDef false "localBoundExpr" ((PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignBound")) (EVar "fs"))))
(DFunDef false "localBoundExpr" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EVar "localBoundExpr") (EVar "i"))))
(DFunDef false "localBoundExpr" ((PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "lo")) (EApp (EVar "localBoundExpr") (EVar "hi"))))
(DFunDef false "localBoundExpr" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "lo")) (EApp (EVar "localBoundExpr") (EVar "hi"))))
(DFunDef false "localBoundExpr" ((PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "e0")) (EApp (EVar "localBoundExpr") (EVar "lo"))) (EApp (EVar "localBoundExpr") (EVar "hi"))))
(DFunDef false "localBoundExpr" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "doStmtBound")) (EVar "stmts")))
(DFunDef false "localBoundExpr" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "doStmtBound")) (EVar "stmts")))
(DFunDef false "localBoundExpr" ((PCon "EAnnot" (PVar "e0") PWild)) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EVar "interpBound")) (EVar "parts")))
(DFunDef false "localBoundExpr" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EVar "guardArmBound")) (EVar "arms")))
(DFunDef false "localBoundExpr" ((PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild))) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild))) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EHeadAnnot" (PVar "e0") PWild)) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EAsPat" PWild (PVar "e0"))) (EApp (EVar "localBoundExpr") (EVar "e0")))
(DFunDef false "localBoundExpr" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EDictApp "flatMap") (EVar "mapLitPairBound")) (EVar "kvs")))
(DFunDef false "localBoundExpr" ((PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "localBoundExpr")) (EVar "es")))
(DFunDef false "localBoundExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "localBoundExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "localBoundExpr" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "letBindBound" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "letBindBound" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "funClauseBound")) (EVar "clauses")))
(DTypeSig false "funClauseBound" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "funClauseBound" ((PCon "FunClause" (PVar "ps") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "patBindings")) (EVar "ps")) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DTypeSig false "armBound" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBound" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBound")) (EVar "gs"))) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DTypeSig false "guardBound" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBound" ((PCon "GBool" (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "guardBound" ((PCon "GBind" (PVar "p") (PVar "e"))) (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e"))))
(DTypeSig false "guardArmBound" (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardArmBound" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBound")) (EVar "gs")) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DTypeSig false "fieldAssignBound" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldAssignBound" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DTypeSig false "doStmtBound" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doStmtBound" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DFunDef false "doStmtBound" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e"))))
(DFunDef false "doStmtBound" ((PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EBinOp "++" (EApp (EVar "patBindings") (EVar "p")) (EApp (EVar "localBoundExpr") (EVar "e"))))
(DFunDef false "doStmtBound" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DTypeSig false "interpBound" (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "interpBound" ((PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "interpBound" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "localBoundExpr") (EVar "e")))
(DTypeSig false "mapLitPairBound" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "mapLitPairBound" ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EApp (EVar "localBoundExpr") (EVar "k")) (EApp (EVar "localBoundExpr") (EVar "v"))))
(DTypeSig false "declLocalBound" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declLocalBound" ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "patBindings")) (EVar "ps")) (EApp (EVar "localBoundExpr") (EVar "body"))))
(DFunDef false "declLocalBound" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declLocalBound") (EVar "d")))
(DFunDef false "declLocalBound" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (EVar "letBindBound")) (EVar "binds")))
(DFunDef false "declLocalBound" ((PVar "d")) (EApp (EApp (EDictApp "flatMap") (EVar "localBoundExpr")) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig true "localBoundNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localBoundNames" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "declLocalBound")) (EVar "prog")))
(DTypeSig true "bindsLocalName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "bindsLocalName" ((PVar "name") (PVar "prog")) (EApp (EApp (EVar "anyList") (EApp (EVar "declBindsLocal") (EVar "name"))) (EVar "prog")))
(DTypeSig false "declBindsLocal" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declBindsLocal" ((PVar "name") (PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "patsBindName") (EVar "name")) (EVar "ps")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DFunDef false "declBindsLocal" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declBindsLocal") (EVar "name")) (EVar "d")))
(DFunDef false "declBindsLocal" ((PVar "name") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "anyList") (EApp (EVar "letBindBinds") (EVar "name"))) (EVar "binds")))
(DFunDef false "declBindsLocal" ((PVar "name") (PVar "d")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "patsBindName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))
(DFunDef false "patsBindName" ((PVar "name") (PVar "ps")) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))))) (EVar "ps")))
(DTypeSig false "exprBindsLocal" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELam" (PVar "ps") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "patsBindName") (EVar "name")) (EVar "ps")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELet" PWild PWild (PVar "p") (PVar "e1") (PVar "e2"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e1"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e2"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELetGroup" (PVar "bs") (PVar "e2"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "letBindBinds") (EVar "name"))) (EVar "bs")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e2"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "anyList") (EApp (EVar "armBinds") (EVar "name"))) (EVar "arms"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EApp" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "c")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "t"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "el"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "a")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "b"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EFieldAccess" (PVar "e0") PWild PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldAssignBinds") (EVar "name"))) (EVar "fs")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldAssignBinds") (EVar "name"))) (EVar "fs"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldAssignBinds") (EVar "name"))) (EVar "fs"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "i"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "lo")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "hi"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "lo")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "hi"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "lo"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "hi"))))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "stmtBinds") (EVar "name"))) (EVar "stmts")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "stmtBinds") (EVar "name"))) (EVar "stmts")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EAnnot" (PVar "e0") PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "interpBinds") (EVar "name"))) (EVar "parts")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "anyList") (EApp (EVar "guardArmBinds") (EVar "name"))) (EVar "arms")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EHeadAnnot" (PVar "e0") PWild)) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EAsPat" PWild (PVar "e0"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e0")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EVar "anyList") (EApp (EVar "mapLitPairBinds") (EVar "name"))) (EVar "kvs")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprBindsLocal") (EVar "name"))) (EVar "es")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "exprBindsLocal" ((PVar "name") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "exprBindsLocal" (PWild (POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ESection" (PCon "SecBare" PWild PWild)) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "letBindBinds" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "Bool"))))
(DFunDef false "letBindBinds" ((PVar "name") (PCon "LetBind" (PVar "bound") (PVar "clauses") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "bound") (EVar "name")) (EApp (EApp (EVar "anyList") (EApp (EVar "funClauseBinds") (EVar "name"))) (EVar "clauses"))))
(DTypeSig false "funClauseBinds" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Bool"))))
(DFunDef false "funClauseBinds" ((PVar "name") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EBinOp "||" (EApp (EApp (EVar "patsBindName") (EVar "name")) (EVar "ps")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DTypeSig false "armBinds" (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyCon "Bool"))))
(DFunDef false "armBinds" ((PVar "name") (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "anyList") (EApp (EVar "guardBinds") (EVar "name"))) (EVar "gs"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DTypeSig false "guardBinds" (TyFun (TyCon "String") (TyFun (TyCon "Guard") (TyCon "Bool"))))
(DFunDef false "guardBinds" ((PVar "name") (PCon "GBool" (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "guardBinds" ((PVar "name") (PCon "GBind" (PVar "p") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e"))))
(DTypeSig false "guardArmBinds" (TyFun (TyCon "String") (TyFun (TyCon "GuardArm") (TyCon "Bool"))))
(DFunDef false "guardArmBinds" ((PVar "name") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "guardBinds") (EVar "name"))) (EVar "gs")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "body"))))
(DTypeSig false "fieldAssignBinds" (TyFun (TyCon "String") (TyFun (TyCon "FieldAssign") (TyCon "Bool"))))
(DFunDef false "fieldAssignBinds" ((PVar "name") (PCon "FieldAssign" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DTypeSig false "stmtBinds" (TyFun (TyCon "String") (TyFun (TyCon "DoStmt") (TyCon "Bool"))))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoBind" (PVar "p") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e"))))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "patBindings") (EVar "p"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e"))))
(DFunDef false "stmtBinds" ((PVar "name") (PCon "DoAssign" PWild (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DTypeSig false "interpBinds" (TyFun (TyCon "String") (TyFun (TyCon "InterpPart") (TyCon "Bool"))))
(DFunDef false "interpBinds" (PWild (PCon "InterpStr" PWild)) (EVar "False"))
(DFunDef false "interpBinds" ((PVar "name") (PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "e")))
(DTypeSig false "mapLitPairBinds" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "mapLitPairBinds" ((PVar "name") (PTuple (PVar "k") (PVar "v"))) (EBinOp "||" (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "k")) (EApp (EApp (EVar "exprBindsLocal") (EVar "name")) (EVar "v"))))
(DTypeSig false "markWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "markWith" ((PVar "preludeMethods") (PVar "preludeDroppable") (PVar "preludeConstrained") (PVar "prog")) (EBlock (DoLet false false (PVar "prog2") (EApp (EApp (EVar "shadowRename") (EVar "preludeMethods")) (EVar "prog"))) (DoLet false false (PVar "methods") (EBinOp "++" (EVar "preludeMethods") (EApp (EVar "interfaceMethodNames") (EVar "prog2")))) (DoLet false false (PVar "methodSet") (EApp (EApp (EVar "omFromNames") (EVar "methods")) (EVar "omEmpty"))) (DoLet false false (PVar "shadowed") (EApp (EApp (EVar "keepIn") (EVar "preludeDroppable")) (EApp (EVar "userValueNames") (EVar "prog2")))) (DoLet false false (PVar "userConstrained") (EApp (EVar "constrainedFnNames") (EVar "prog2"))) (DoLet false false (PVar "toRemove") (EApp (EApp (EVar "keepNotIn") (EVar "userConstrained")) (EVar "shadowed"))) (DoLet false false (PVar "constrained") (EApp (EApp (EVar "keepNotIn") (EVar "toRemove")) (EBinOp "++" (EVar "preludeConstrained") (EVar "userConstrained")))) (DoLet false false (PVar "constrainedSet") (EApp (EApp (EVar "omFromNames") (EVar "constrained")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "markProgram") (EVar "methodSet")) (EVar "constrainedSet")) (EVar "prog2")))))
(DTypeSig true "markWithPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "markWithPrelude" ((PVar "preludeProg") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "markWith") (EApp (EVar "interfaceMethodNames") (EVar "preludeProg"))) (EApp (EVar "droppablePreludeFns") (EVar "preludeProg"))) (EApp (EVar "constrainedFnNames") (EVar "preludeProg"))) (EVar "prog")))
(DTypeSig true "markerFor" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "markerFor" ((PVar "preludeProg")) (EBlock (DoLet false false (PVar "preludeMethods") (EApp (EVar "interfaceMethodNames") (EVar "preludeProg"))) (DoLet false false (PVar "preludeDroppable") (EApp (EVar "droppablePreludeFns") (EVar "preludeProg"))) (DoLet false false (PVar "preludeConstrained") (EApp (EVar "constrainedFnNames") (EVar "preludeProg"))) (DoExpr (ELam ((PVar "prog")) (EApp (EApp (EApp (EApp (EVar "markWith") (EVar "preludeMethods")) (EVar "preludeDroppable")) (EVar "preludeConstrained")) (EVar "prog"))))))
