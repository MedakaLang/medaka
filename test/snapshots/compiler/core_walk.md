# META
source_lines=721
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/core_walk.mdk — exhaustive traversal of Core IR: a bottom-up
-- rewrite, a pre-order fold, and the pattern-binder collector.
--
-- Every `CExpr` constructor is named in `mapChildren` and `foldKids`, and
-- neither ends in a catch-all, so a constructor added to `ir/core_ir.mdk` cannot
-- be skipped silently.  The walk visits the expressions a node holds: guard
-- expressions, arm bodies, let-group clause bodies, block statements and record
-- fields.  Patterns, decision trees, routes and call sites are data it carries
-- along unchanged.  A `CDecision` rewrites its scrutinee and its arms; its tree
-- refers to arms by index, and the walk keeps every arm in place, so the tree
-- stays valid.

import frontend.ast as A
import frontend.ast.{Pat(..), RecPatField(..), BinderId, patBindings}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey, omInsert}
import support.util.{fallthroughName, lenKey}
import ir.core_ir.{
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CField(..),
  CGuard(..),
  CImplBody(..),
  CImplEntry(..),
  CProgram(..),
  CStmt(..),
}

-- Rewrite every node bottom-up: a node's children first, then [f] at the node.
export
rewriteExpr : (CExpr -> CExpr) -> CExpr -> CExpr
rewriteExpr f e = f (mapChildren (rewriteExpr f) e)

-- Rewrite every clause body, impl entry body and local binding of a program.
export
rewriteProgram : (CExpr -> CExpr) -> CProgram -> CProgram
rewriteProgram f = mapProgram (mapBindBodies (rewriteExpr f)) (rewriteImpl f)

-- A program with [fb] on every top-level binding and [fi] on every impl entry.
mapProgram : (CBind -> CBind) ->
  (CImplEntry -> CImplEntry) ->
  CProgram ->
  CProgram
mapProgram fb fi (CProgram binds ctorArs ctorTypes impls mctx facts) =
  CProgram (map fb binds) ctorArs ctorTypes (map fi impls) mctx facts

-- A binding with [g] on each of its clauses.
mapBindClauses : (CClause -> CClause) -> CBind -> CBind
mapBindClauses g (CBind n clauses site bid) = CBind n (map g clauses) site bid

-- Rewrite bottom-up like `rewriteExpr`; [f] also receives the names bound by
-- the binders enclosing the node.  A top-level name is not in the scope, and
-- the binding rules are `core_lint.exprFaults`'s: a recursive `let` binds its
-- pattern in its own right-hand side, a guard pattern binds for the later
-- guards and the arm body, a let-group name binds in every clause.
export
rewriteExprScoped : (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
rewriteExprScoped f s e = f s (mapChildrenScoped f s e)

-- `rewriteProgram` with the scope: clause and impl parameters seed it.
export
rewriteProgramScoped : (OrdMap Unit -> CExpr -> CExpr) -> CProgram -> CProgram
rewriteProgramScoped f = mapProgram (scopedBind f omEmpty) (scopedImpl f)

-- A program with [f] on every clause body and impl entry body, given the names
-- the body's parameters bind.
export
mapBodies : (OrdMap Unit -> CExpr -> CExpr) -> CProgram -> CProgram
mapBodies f =
  mapProgram
    (mapBindClauses ((CClause pats body) =>
      CClause pats (f (bindPats pats omEmpty) body)))
    (mapImplBody (pats body => f (bindPats pats omEmpty) body))

-- `mapBodies`, with [f] also given a word for the body's owner: a top-level
-- binding's name, the same for each of its clauses, or an impl entry's interface,
-- instance and method.  No two owners of a program share a word.
export
mapOwnedBodies : (String -> OrdMap Unit -> CExpr -> CExpr) ->
  CProgram ->
  CProgram
mapOwnedBodies f =
  mapProgram
    (b => match b
      CBind name _ _ _ =>
        mapBindClauses
          ((CClause pats body) =>
            CClause pats (f name (bindPats pats omEmpty) body))
          b)
    (ent =>
      mapImplBody
        (pats body => f (entryOwnerWord ent) (bindPats pats omEmpty) body)
        ent)

-- A top-level binding's name has no space, so no entry's word is one.
entryOwnerWord : CImplEntry -> String
entryOwnerWord (CImplEntry method _ _ (CImplTagged _ key iface _ _ _ _)) =
  "impl \{lenKey iface}\{lenKey key}\{method}"
entryOwnerWord (CImplEntry method _ _ (CImplDefault iface tag key _ _ _ _)) =
  "default \{lenKey iface}\{lenKey tag}\{lenKey key}\{method}"

-- Fold [f] over every node, a node before its children, children left to right.
export
foldExpr : (a -> CExpr -> a) -> a -> CExpr -> a
foldExpr f acc0 e0 = go acc0 e0
  where
    go acc e = foldKids go (f acc e) e

-- The number of nodes `foldExpr` visits in [e].
export
nodeCount : CExpr -> Int
nodeCount e = foldExpr (n _ => n + 1) 0 e

export
isLambda : CExpr -> Bool
isLambda (CLam _ _) = True
isLambda _ = False

-- Every name a pattern binds, in source order: `PRec` puns included, an or-pattern
-- by its first alternative.  Total over `Pat`: `ast.patBindings` names every
-- constructor.
export
patBinders : Pat -> List String
patBinders p = patBindings p

-- Binder identities follow the same order and first-alternative rule as names.
export
patBinderIds : Pat -> List (String, BinderId)
patBinderIds p = A.patBinders p

-- Every name a guard binds: a pattern guard's pattern binders, none for a test.
export
guardBinders : CGuard -> List String
guardBinders (CGBind p _) = patBinders p
guardBinders (CGBool _) = []

rewriteImpl : (CExpr -> CExpr) -> CImplEntry -> CImplEntry
rewriteImpl f = mapImplBody (_ body => rewriteExpr f body)

-- Rebuild an impl entry with [g] applied to its body; [g] also sees the entry's
-- parameter patterns.
mapImplBody : (List Pat -> CExpr -> CExpr) -> CImplEntry -> CImplEntry
mapImplBody g = mapImplClause (pats body => (pats, g pats body))

-- Rebuild an impl entry with [g] applied to its parameter patterns and body.
mapImplClause : (List Pat -> CExpr -> (List Pat, CExpr)) ->
  CImplEntry ->
  CImplEntry
mapImplClause g (CImplEntry n s d (CImplTagged tag key iface sym ps pats body)) =
  let (pats2, body2) = g pats body
  CImplEntry n s d (CImplTagged tag key iface sym ps pats2 body2)
mapImplClause g (CImplEntry n s d (CImplDefault ifaceId tag key sym ps pats body)) =
  let (pats2, body2) = g pats body
  CImplEntry n s d (CImplDefault ifaceId tag key sym ps pats2 body2)

-- One-level rebuild: [g] on each immediate sub-expression.
export
mapChildren : (CExpr -> CExpr) -> CExpr -> CExpr
mapChildren _ (CLit l) = CLit l
mapChildren _ (CVar x addr) = CVar x addr
mapChildren g (CApp h args site) = CApp (g h) (map g args) site
mapChildren g (CLam pats body) = CLam pats (g body)
mapChildren g (CLet r pat rhs body) = CLet r pat (g rhs) (g body)
mapChildren g (CLetGroup binds body) =
  CLetGroup (map (mapBindBodies g) binds) (g body)
mapChildren g (CMatch scrut arms) = CMatch (g scrut) (map (mapArm g) arms)
mapChildren g (CDecision scrut arms tree) =
  CDecision (g scrut) (map (mapArm g) arms) tree
mapChildren g (CIf c t e) = CIf (g c) (g t) (g e)
mapChildren g (CBinPrim op l r tag site) = CBinPrim op (g l) (g r) tag site
mapChildren g (CUnOp op x tag loc) = CUnOp op (g x) tag loc
mapChildren g (CTuple es) = CTuple (map g es)
mapChildren g (CList es) = CList (map g es)
mapChildren g (CRecord name fields) = CRecord name (map (mapField g) fields)
mapChildren g (CFieldAccess x label name ord) =
  CFieldAccess (g x) label name ord
mapChildren g (CRecordUpdate name base fields) =
  CRecordUpdate name (g base) (map (mapField g) fields)
mapChildren g (CVariantUpdate con base fields) =
  CVariantUpdate con (g base) (map (mapField g) fields)
mapChildren g (CArray es) = CArray (map g es)
mapChildren g (CRangeList lo hi incl) = CRangeList (g lo) (g hi) incl
mapChildren g (CRangeArray lo hi incl) = CRangeArray (g lo) (g hi) incl
mapChildren g (CBlock stmts) = CBlock (map (mapStmt g) stmts)
mapChildren _ (CMethod name ev) = CMethod name ev
mapChildren _ (CDict name rs) = CDict name rs
mapChildren g (CStatic e) = CStatic (g e)

mapBindBodies : (CExpr -> CExpr) -> CBind -> CBind
mapBindBodies g (CBind n clauses site bid) =
  CBind n (map (mapClauseBody g) clauses) site bid

mapClauseBody : (CExpr -> CExpr) -> CClause -> CClause
mapClauseBody g (CClause pats body) = CClause pats (g body)

mapArm : (CExpr -> CExpr) -> CArm -> CArm
mapArm g (CArm pat guards body) = CArm pat (map (mapGuard g) guards) (g body)
mapArm g (CArmAlt pat guards owner) =
  CArmAlt pat (map (mapGuard g) guards) owner

mapGuard : (CExpr -> CExpr) -> CGuard -> CGuard
mapGuard g (CGBool e) = CGBool (g e)
mapGuard g (CGBind p e) = CGBind p (g e)

mapStmt : (CExpr -> CExpr) -> CStmt -> CStmt
mapStmt g (CSExpr e) = CSExpr (g e)
mapStmt g (CSLet r pat e) = CSLet r pat (g e)
mapStmt g (CSAssign x e) = CSAssign x (g e)

mapField : (CExpr -> CExpr) -> CField -> CField
mapField g (CField k o e) = CField k o (g e)

-- Fold [g] over the immediate sub-expressions of a node, in the order
-- `mapChildren` rebuilds them.  No list of children is built: the optimizer
-- passes count and search bodies with this walk.
export
foldKids : (a -> CExpr -> a) -> a -> CExpr -> a
foldKids _ acc (CLit _) = acc
foldKids _ acc (CVar _ _) = acc
foldKids g acc (CApp h args _) = foldEach g (g acc h) args
foldKids g acc (CLam _ body) = g acc body
foldKids g acc (CLet _ _ rhs body) = g (g acc rhs) body
foldKids g acc (CLetGroup binds body) =
  g (fold (foldBindClauses g) acc binds) body
foldKids g acc (CMatch scrut arms) = fold (foldArm g) (g acc scrut) arms
foldKids g acc (CDecision scrut arms _) = fold (foldArm g) (g acc scrut) arms
foldKids g acc (CIf c t e) = g (g (g acc c) t) e
foldKids g acc (CBinPrim _ l r _ _) = g (g acc l) r
foldKids g acc (CUnOp _ x _ _) = g acc x
foldKids g acc (CTuple es) = foldEach g acc es
foldKids g acc (CList es) = foldEach g acc es
foldKids g acc (CRecord _ fields) =
  fold (acc' field => g acc' (fieldExpr field)) acc fields
foldKids g acc (CFieldAccess x _ _ _) = g acc x
foldKids g acc (CRecordUpdate _ base fields) =
  fold (acc' field => g acc' (fieldExpr field)) (g acc base) fields
foldKids g acc (CVariantUpdate _ base fields) =
  fold (acc' field => g acc' (fieldExpr field)) (g acc base) fields
foldKids g acc (CArray es) = foldEach g acc es
foldKids g acc (CRangeList lo hi _) = g (g acc lo) hi
foldKids g acc (CRangeArray lo hi _) = g (g acc lo) hi
foldKids g acc (CBlock stmts) =
  fold (acc' stmt => g acc' (stmtExpr stmt)) acc stmts
foldKids _ acc (CMethod _ _) = acc
foldKids _ acc (CDict _ _) = acc
foldKids g acc (CStatic e) = g acc e

foldEach : (a -> CExpr -> a) -> a -> List CExpr -> a
foldEach g acc0 es0 = go acc0 es0
  where
    go acc [] = acc
    go acc (e :: es) = go (g acc e) es

-- `foldExpr` over the body of each clause of a binding.
export
foldBindBodies : (a -> CExpr -> a) -> a -> CBind -> a
foldBindBodies f = foldBindClauses (foldExpr f)

-- Fold [g] over the body of each clause of a binding, the bodies' roots only.
foldBindClauses : (a -> CExpr -> a) -> a -> CBind -> a
foldBindClauses g acc (CBind _ clauses _ _) =
  fold (acc' clause => g acc' (clauseBody clause)) acc clauses

foldArm : (a -> CExpr -> a) -> a -> CArm -> a
foldArm g acc (CArm _ guards body) =
  g (fold (acc' guard => g acc' (guardExpr guard)) acc guards) body
foldArm g acc (CArmAlt _ guards _) =
  fold (acc' guard => g acc' (guardExpr guard)) acc guards

export
clauseBody : CClause -> CExpr
clauseBody (CClause _ body) = body

export
bindName : CBind -> String
bindName (CBind n _ _ _) = n

export
bindNames : List CBind -> List String
bindNames binds = map bindName binds

export
implName : CImplEntry -> String
implName (CImplEntry n _ _ _) = n

export
armChildren : CArm -> List CExpr
armChildren (CArm _ guards body) = map guardExpr guards ++ [body]
armChildren (CArmAlt _ guards _) = map guardExpr guards

guardExpr : CGuard -> CExpr
guardExpr (CGBool e) = e
guardExpr (CGBind _ e) = e

export
stmtExpr : CStmt -> CExpr
stmtExpr (CSExpr e) = e
stmtExpr (CSLet _ _ e) = e
stmtExpr (CSAssign _ e) = e

export
fieldExpr : CField -> CExpr
fieldExpr (CField _ _ e) = e

-- The scope extended with every name the patterns bind.
export
bindPats : List Pat -> OrdMap Unit -> OrdMap Unit
bindPats [] scope = scope
bindPats (p :: rest) scope = bindPats rest (bindPat p scope)

-- The scope extended with every name [p] binds.  A variable and a wildcard,
-- which most patterns of a Core program are, build no list of names.
export
bindPat : Pat -> OrdMap Unit -> OrdMap Unit
bindPat (PVar x _ _) scope = omInsert x () scope
bindPat PWild scope = scope
bindPat p scope = omFromNames (patBinders p) scope

-- The names [body] reads that no binder of its own binds, [params] excepted, the
-- last read first.  A method or constrained-function occurrence reads its name
-- too.
export
freeNames : List String -> CExpr -> List String
freeNames params body =
  foldExprScoped
    (scope seen e => match readName e
      Some x if not (omHasKey x scope) => x :: seen
      _ => seen)
    (omFromNames params omEmpty)
    []
    body

-- The names a binder at the root of [e] binds in the expressions it holds.
export
bindersAt : CExpr -> List String
bindersAt (CLam pats _) = flatMap patBinders pats
bindersAt (CLet _ pat _ _) = patBinders pat
bindersAt (CLetGroup binds _) = bindNames binds ++ flatMap clauseBinders binds
bindersAt (CMatch _ arms) = flatMap armBinders arms
bindersAt (CDecision _ arms _) = flatMap armBinders arms
bindersAt (CBlock stmts) = flatMap stmtBinders stmts
bindersAt _ = []

clauseBinders : CBind -> List String
clauseBinders (CBind _ clauses _ _) =
  flatMap ((CClause pats _) => flatMap patBinders pats) clauses

-- The names an arm binds for the body it runs: its pattern's and its guards'.
export
armBinders : CArm -> List String
armBinders (CArm pat guards _) = patBinders pat ++ flatMap guardBinders guards
armBinders (CArmAlt pat guards _) =
  patBinders pat ++ flatMap guardBinders guards

export
stmtBinders : CStmt -> List String
stmtBinders (CSLet _ pat _) = patBinders pat
stmtBinders _ = []

-- The name a variable, method or constrained-function occurrence reads.
export
readName : CExpr -> Option String
readName (CVar x _) = Some x
readName (CMethod x _) = Some x
readName (CDict x _) = Some x
readName _ = None

-- `foldExpr` with the names bound by the binders between the root and the node
-- added to [scope], by the rules of `rewriteExprScoped`.
export
foldExprScoped : (OrdMap Unit -> a -> CExpr -> a) ->
  OrdMap Unit ->
  a ->
  CExpr ->
  a
foldExprScoped f s acc e = foldKidsScoped f s (f s acc e) e

foldKidsScoped : (OrdMap Unit -> a -> CExpr -> a) ->
  OrdMap Unit ->
  a ->
  CExpr ->
  a
foldKidsScoped f s acc (CLam pats body) =
  foldExprScoped f (bindPats pats s) acc body
foldKidsScoped f s acc (CLet isRec pat rhs body) =
  let inner = bindPat pat s
  foldExprScoped
    f
    inner
    (foldExprScoped f (if isRec then inner else s) acc rhs)
    body
foldKidsScoped f s acc (CLetGroup binds body) =
  let inner = omFromNames (bindNames binds) s
  let clauses = flatMap ((CBind _ cs _ _) => cs) binds
  foldExprScoped
    f
    inner
    (fold
      (acc' (CClause pats rhs) =>
        foldExprScoped f (bindPats pats inner) acc' rhs)
      acc
      clauses)
    body
foldKidsScoped f s acc (CMatch scrut arms) =
  fold (foldArmScoped f s) (foldExprScoped f s acc scrut) arms
foldKidsScoped f s acc (CDecision scrut arms _) =
  fold (foldArmScoped f s) (foldExprScoped f s acc scrut) arms
foldKidsScoped f s acc (CBlock stmts) = foldStmtsScoped f s acc stmts
foldKidsScoped f s acc e = foldKids (foldExprScoped f s) acc e

foldArmScoped : (OrdMap Unit -> a -> CExpr -> a) ->
  OrdMap Unit ->
  a ->
  CArm ->
  a
foldArmScoped f s acc (CArm pat guards body) =
  let (acc2, inner) = foldGuardsScoped f (bindPat pat s) acc guards
  foldExprScoped f inner acc2 body
foldArmScoped f s acc (CArmAlt pat guards _) =
  fst (foldGuardsScoped f (bindPat pat s) acc guards)

foldGuardsScoped : (OrdMap Unit -> a -> CExpr -> a) ->
  OrdMap Unit ->
  a ->
  List CGuard ->
  (a, OrdMap Unit)
foldGuardsScoped _ s acc [] = (acc, s)
foldGuardsScoped f s acc ((CGBool e) :: rest) =
  foldGuardsScoped f s (foldExprScoped f s acc e) rest
foldGuardsScoped f s acc ((CGBind p e) :: rest) =
  foldGuardsScoped f (bindPat p s) (foldExprScoped f s acc e) rest

foldStmtsScoped : (OrdMap Unit -> a -> CExpr -> a) ->
  OrdMap Unit ->
  a ->
  List CStmt ->
  a
foldStmtsScoped _ _ acc [] = acc
foldStmtsScoped f s acc ((CSLet isRec pat e) :: rest) =
  let inner = bindPat pat s
  foldStmtsScoped
    f
    inner
    (foldExprScoped f (if isRec then inner else s) acc e)
    rest
foldStmtsScoped f s acc (stmt :: rest) =
  foldStmtsScoped f s (foldExprScoped f s acc (stmtExpr stmt)) rest

scopedBind : (OrdMap Unit -> CExpr -> CExpr) -> OrdMap Unit -> CBind -> CBind
scopedBind f s = mapBindClauses (scopedClause f s)

scopedClause : (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  CClause ->
  CClause
scopedClause f s (CClause pats body) =
  CClause pats (rewriteExprScoped f (bindPats pats s) body)

scopedImpl : (OrdMap Unit -> CExpr -> CExpr) -> CImplEntry -> CImplEntry
scopedImpl f =
  mapImplBody (pats body => rewriteExprScoped f (bindPats pats omEmpty) body)

-- One-level rebuild with the scope each sub-expression sees.
mapChildrenScoped : (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
mapChildrenScoped _ _ (CLit l) = CLit l
mapChildrenScoped _ _ (CVar x addr) = CVar x addr
mapChildrenScoped f s (CApp h args site) =
  CApp (rewriteExprScoped f s h) (map (rewriteExprScoped f s) args) site
mapChildrenScoped f s (CLam pats body) =
  CLam pats (rewriteExprScoped f (bindPats pats s) body)
mapChildrenScoped f s (CLet isRec pat rhs body) =
  let inner = bindPats [pat] s
  CLet
    isRec
    pat
    (rewriteExprScoped f (if isRec then inner else s) rhs)
    (rewriteExprScoped f inner body)
mapChildrenScoped f s (CLetGroup binds body) =
  let inner = omFromNames (bindNames binds) s
  CLetGroup (map (scopedBind f inner) binds) (rewriteExprScoped f inner body)
mapChildrenScoped f s (CMatch scrut arms) =
  CMatch (rewriteExprScoped f s scrut) (map (scopedArm f s) arms)
mapChildrenScoped f s (CDecision scrut arms tree) =
  CDecision (rewriteExprScoped f s scrut) (map (scopedArm f s) arms) tree
mapChildrenScoped f s (CIf c t e) =
  CIf
    (rewriteExprScoped f s c)
    (rewriteExprScoped f s t)
    (rewriteExprScoped f s e)
mapChildrenScoped f s (CBinPrim op l r tag site) =
  CBinPrim op (rewriteExprScoped f s l) (rewriteExprScoped f s r) tag site
mapChildrenScoped f s (CUnOp op x tag loc) =
  CUnOp op (rewriteExprScoped f s x) tag loc
mapChildrenScoped f s (CTuple es) = CTuple (map (rewriteExprScoped f s) es)
mapChildrenScoped f s (CList es) = CList (map (rewriteExprScoped f s) es)
mapChildrenScoped f s (CRecord name fields) =
  CRecord name (map (mapField (rewriteExprScoped f s)) fields)
mapChildrenScoped f s (CFieldAccess x label name ord) =
  CFieldAccess (rewriteExprScoped f s x) label name ord
mapChildrenScoped f s (CRecordUpdate name base fields) =
  CRecordUpdate
    name
    (rewriteExprScoped f s base)
    (map (mapField (rewriteExprScoped f s)) fields)
mapChildrenScoped f s (CVariantUpdate con base fields) =
  CVariantUpdate
    con
    (rewriteExprScoped f s base)
    (map (mapField (rewriteExprScoped f s)) fields)
mapChildrenScoped f s (CArray es) = CArray (map (rewriteExprScoped f s) es)
mapChildrenScoped f s (CRangeList lo hi incl) =
  CRangeList (rewriteExprScoped f s lo) (rewriteExprScoped f s hi) incl
mapChildrenScoped f s (CRangeArray lo hi incl) =
  CRangeArray (rewriteExprScoped f s lo) (rewriteExprScoped f s hi) incl
mapChildrenScoped f s (CBlock stmts) = CBlock (scopedStmts f s stmts)
mapChildrenScoped _ _ (CMethod name ev) = CMethod name ev
mapChildrenScoped _ _ (CDict name rs) = CDict name rs
mapChildrenScoped f s (CStatic e) = CStatic (rewriteExprScoped f s e)

-- A guard pattern binds for the guards after it and for the body.
scopedArm : (OrdMap Unit -> CExpr -> CExpr) -> OrdMap Unit -> CArm -> CArm
scopedArm f s (CArm pat guards body) =
  let (guards2, inner) = scopedGuards f (bindPats [pat] s) guards
  CArm pat guards2 (rewriteExprScoped f inner body)
scopedArm f s (CArmAlt pat guards owner) =
  CArmAlt pat (fst (scopedGuards f (bindPats [pat] s) guards)) owner

scopedGuards : (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  List CGuard ->
  (List CGuard, OrdMap Unit)
scopedGuards _ s [] = ([], s)
scopedGuards f s ((CGBool e) :: rest) =
  let (more, out) = scopedGuards f s rest
  (CGBool (rewriteExprScoped f s e) :: more, out)
scopedGuards f s ((CGBind p e) :: rest) =
  let (more, out) = scopedGuards f (bindPats [p] s) rest
  (CGBind p (rewriteExprScoped f s e) :: more, out)

scopedStmts : (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  List CStmt ->
  List CStmt
scopedStmts _ _ [] = []
scopedStmts f s ((CSExpr e) :: rest) =
  CSExpr (rewriteExprScoped f s e) :: scopedStmts f s rest
scopedStmts f s ((CSAssign x e) :: rest) =
  CSAssign x (rewriteExprScoped f s e) :: scopedStmts f s rest
scopedStmts f s ((CSLet isRec pat e) :: rest) =
  let inner = bindPats [pat] s
  CSLet isRec pat (rewriteExprScoped f (if isRec then inner else s) e)
    :: scopedStmts f inner rest

-- Rename every local binder for which [f] answers `Some`, and each occurrence it
-- binds.  Free occurrences stay.  The scope rules are `rewriteExprScoped`'s, so
-- an occurrence is renamed exactly when `core_lint.exprFaults` resolves it to a
-- binder, a local constrained function's `CDict` heads included; [f] depends on
-- the name alone, so a shadowing chain keeps its shape.
export
renameBinders : (String -> Option String) -> CExpr -> CExpr
renameBinders f e = renameIn f omEmpty e

-- `renameBinders` over every clause body and impl entry; a top-level name and
-- an impl method name keep their spelling, parameters and local binders do not.
export
renameProgramBinders : (String -> Option String) -> CProgram -> CProgram
renameProgramBinders f = mapProgram (renameBind f omEmpty) (renameImpl f)

renamed : (String -> Option String) -> String -> String
renamed f x = optionOr x (f x)

renameOcc : (String -> Option String) -> OrdMap Unit -> String -> String
renameOcc f s x = if omHasKey x s then renamed f x else x

renamePat : (String -> Option String) -> Pat -> Pat
renamePat f (PVar x loc bid) = PVar (renamed f x) loc bid
renamePat f (PAs x loc bid p) = PAs (renamed f x) loc bid (renamePat f p)
renamePat f (PCon c org ps) = PCon c org (map (renamePat f) ps)
renamePat f (PCons a b) = PCons (renamePat f a) (renamePat f b)
renamePat f (PTuple ps) = PTuple (map (renamePat f) ps)
renamePat f (PList ps) = PList (map (renamePat f) ps)
renamePat f (POr ps) = POr (map (renamePat f) ps)
renamePat f (PRec c org fields open) =
  PRec c org (map (renameRecField f) fields) open
renamePat f (PLoc _ p) = renamePat f p
renamePat f (PAnn p t) = PAnn (renamePat f p) t
renamePat _ PWild = PWild
renamePat _ (PLit l) = PLit l
renamePat _ (PRng lo hi incl) = PRng lo hi incl

renameRecField : (String -> Option String) -> RecPatField -> RecPatField
renameRecField f (RecPatField label loc bid None) = match f label
  Some y => RecPatField label loc bid (Some (PVar y loc bid))
  None => RecPatField label loc bid None
renameRecField f (RecPatField label loc bid (Some p)) =
  RecPatField label loc bid (Some (renamePat f p))

renameBind : (String -> Option String) -> OrdMap Unit -> CBind -> CBind
renameBind f s = mapBindClauses (renameClause f s)

renameClause : (String -> Option String) -> OrdMap Unit -> CClause -> CClause
renameClause f s (CClause pats body) =
  CClause (map (renamePat f) pats) (renameIn f (bindPats pats s) body)

renameImpl : (String -> Option String) -> CImplEntry -> CImplEntry
renameImpl f = mapImplClause (pats body => (
  map (renamePat f) pats,
  renameIn f (bindPats pats omEmpty) body,
))

renameIn : (String -> Option String) -> OrdMap Unit -> CExpr -> CExpr
renameIn _ _ (CLit l) = CLit l
renameIn f s (CVar x addr) = CVar (renameOcc f s x) addr
renameIn f s (CApp h args site) =
  CApp (renameIn f s h) (map (renameIn f s) args) site
renameIn f s (CLam pats body) =
  CLam (map (renamePat f) pats) (renameIn f (bindPats pats s) body)
renameIn f s (CLet isRec pat rhs body) =
  let inner = bindPats [pat] s
  CLet
    isRec
    (renamePat f pat)
    (renameIn f (if isRec then inner else s) rhs)
    (renameIn f inner body)
renameIn f s (CLetGroup binds body) =
  let inner = omFromNames (bindNames binds) s
  CLetGroup
    (map
      ((CBind n clauses site bid) =>
        CBind (renamed f n) (map (renameClause f inner) clauses) site bid)
      binds)
    (renameIn f inner body)
renameIn f s (CMatch scrut arms) =
  CMatch (renameIn f s scrut) (map (renameArm f s) arms)
renameIn f s (CDecision scrut arms tree) =
  CDecision (renameIn f s scrut) (map (renameArm f s) arms) tree
renameIn f s (CIf c t e) =
  CIf (renameIn f s c) (renameIn f s t) (renameIn f s e)
renameIn f s (CBinPrim op l r tag site) =
  CBinPrim op (renameIn f s l) (renameIn f s r) tag site
renameIn f s (CUnOp op x tag loc) = CUnOp op (renameIn f s x) tag loc
renameIn f s (CTuple es) = CTuple (map (renameIn f s) es)
renameIn f s (CList es) = CList (map (renameIn f s) es)
renameIn f s (CRecord name fields) =
  CRecord name (map (mapField (renameIn f s)) fields)
renameIn f s (CFieldAccess x label name ord) =
  CFieldAccess (renameIn f s x) label name ord
renameIn f s (CRecordUpdate name base fields) =
  CRecordUpdate name (renameIn f s base) (map (mapField (renameIn f s)) fields)
renameIn f s (CVariantUpdate con base fields) =
  CVariantUpdate con (renameIn f s base) (map (mapField (renameIn f s)) fields)
renameIn f s (CArray es) = CArray (map (renameIn f s) es)
renameIn f s (CRangeList lo hi incl) =
  CRangeList (renameIn f s lo) (renameIn f s hi) incl
renameIn f s (CRangeArray lo hi incl) =
  CRangeArray (renameIn f s lo) (renameIn f s hi) incl
renameIn f s (CBlock stmts) = CBlock (renameStmts f s stmts)
renameIn _ _ (CMethod name ev) = CMethod name ev
renameIn f s (CDict name rs) = CDict (renameOcc f s name) rs
renameIn f s (CStatic e) = CStatic (renameIn f s e)

renameArm : (String -> Option String) -> OrdMap Unit -> CArm -> CArm
renameArm f s (CArm pat guards body) =
  let (guards2, inner) = renameGuards f (bindPats [pat] s) guards
  CArm (renamePat f pat) guards2 (renameIn f inner body)
renameArm f s (CArmAlt pat guards owner) =
  CArmAlt
    (renamePat f pat)
    (fst (renameGuards f (bindPats [pat] s) guards))
    owner

renameGuards : (String -> Option String) ->
  OrdMap Unit ->
  List CGuard ->
  (List CGuard, OrdMap Unit)
renameGuards _ s [] = ([], s)
renameGuards f s ((CGBool e) :: rest) =
  let (more, out) = renameGuards f s rest
  (CGBool (renameIn f s e) :: more, out)
renameGuards f s ((CGBind p e) :: rest) =
  let (more, out) = renameGuards f (bindPats [p] s) rest
  (CGBind (renamePat f p) (renameIn f s e) :: more, out)

renameStmts : (String -> Option String) ->
  OrdMap Unit ->
  List CStmt ->
  List CStmt
renameStmts _ _ [] = []
renameStmts f s ((CSExpr e) :: rest) =
  CSExpr (renameIn f s e) :: renameStmts f s rest
renameStmts f s ((CSAssign x e) :: rest) =
  CSAssign (renameOcc f s x) (renameIn f s e) :: renameStmts f s rest
renameStmts f s ((CSLet isRec pat e) :: rest) =
  let inner = bindPats [pat] s
  CSLet isRec (renamePat f pat) (renameIn f (if isRec then inner else s) e)
    :: renameStmts f inner rest

-- [body] reads the fall-through sentinel, which resumes the next clause of the
-- function it is written in.
export
readsFallthrough : CExpr -> Bool
readsFallthrough body = foldExpr (acc e => acc || isFallthrough e) False body

isFallthrough : CExpr -> Bool
isFallthrough (CVar x _) = x == fallthroughName
isFallthrough _ = False

-- The head of nested applications, with the arguments of all of them in order.
export
spineOf : CExpr -> (CExpr, List CExpr)
spineOf (CApp f args _) =
  let (hd, inner) = spineOf f
  (hd, inner ++ args)
spineOf e = (e, [])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("frontend" "ast") "A"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "RecPatField" true) (mem "BinderId" false) (mem "patBindings" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "lenKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true))))
(DTypeSig true "rewriteExpr" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "rewriteExpr" ((PVar "f") (PVar "e")) (EApp (EVar "f") (EApp (EApp (EVar "mapChildren") (EApp (EVar "rewriteExpr") (EVar "f"))) (EVar "e"))))
(DTypeSig true "rewriteProgram" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgram" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EVar "mapBindBodies") (EApp (EVar "rewriteExpr") (EVar "f")))) (EApp (EVar "rewriteImpl") (EVar "f"))))
(DTypeSig false "mapProgram" (TyFun (TyFun (TyCon "CBind") (TyCon "CBind")) (TyFun (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "mapProgram" ((PVar "fb") (PVar "fi") (PCon "CProgram" (PVar "binds") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EVar "fb")) (EVar "binds"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EVar "fi")) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "mapBindClauses" (TyFun (TyFun (TyCon "CClause") (TyCon "CClause")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindClauses" ((PVar "g") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EVar "map") (EVar "g")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig true "rewriteExprScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "rewriteExprScoped" ((PVar "f") (PVar "s") (PVar "e")) (EApp (EApp (EVar "f") (EVar "s")) (EApp (EApp (EApp (EVar "mapChildrenScoped") (EVar "f")) (EVar "s")) (EVar "e"))))
(DTypeSig true "rewriteProgramScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgramScoped" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EApp (EVar "scopedBind") (EVar "f")) (EVar "omEmpty"))) (EApp (EVar "scopedImpl") (EVar "f"))))
(DTypeSig true "mapBodies" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "mapBodies" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EVar "mapBindClauses") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "f") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))) (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EVar "f") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))))
(DTypeSig true "mapOwnedBodies" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "mapOwnedBodies" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") PWild PWild PWild) () (EApp (EApp (EVar "mapBindClauses") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "f") (EVar "name")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "b")))))) (ELam ((PVar "ent")) (EApp (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "f") (EApp (EVar "entryOwnerWord") (EVar "ent"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))) (EVar "ent")))))
(DTypeSig false "entryOwnerWord" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryOwnerWord" ((PCon "CImplEntry" (PVar "method") PWild PWild (PCon "CImplTagged" PWild (PVar "key") (PVar "iface") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "iface")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "key")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DFunDef false "entryOwnerWord" ((PCon "CImplEntry" (PVar "method") PWild PWild (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "iface")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "tag")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "key")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig true "foldExpr" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))))
(DFunDef false "foldExpr" ((PVar "f") (PVar "acc0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "foldKids") (EVar "go")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "e"))) (EVar "e"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "e0"))))
(DTypeSig true "nodeCount" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "nodeCount" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig true "isLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig true "patBinders" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patBinders" ((PVar "p")) (EApp (EVar "patBindings") (EVar "p")))
(DTypeSig true "patBinderIds" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "patBinderIds" ((PVar "p")) (EApp (EVar "A.patBinders") (EVar "p")))
(DTypeSig true "guardBinders" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBinders" ((PCon "CGBind" (PVar "p") PWild)) (EApp (EVar "patBinders") (EVar "p")))
(DFunDef false "guardBinders" ((PCon "CGBool" PWild)) (EListLit))
(DTypeSig false "rewriteImpl" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "rewriteImpl" ((PVar "f")) (EApp (EVar "mapImplBody") (ELam (PWild (PVar "body")) (EApp (EApp (EVar "rewriteExpr") (EVar "f")) (EVar "body")))))
(DTypeSig false "mapImplBody" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapImplBody" ((PVar "g")) (EApp (EVar "mapImplClause") (ELam ((PVar "pats") (PVar "body")) (ETuple (EVar "pats") (EApp (EApp (EVar "g") (EVar "pats")) (EVar "body"))))))
(DTypeSig false "mapImplClause" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapImplClause" ((PVar "g") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EVar "g") (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EVar "pats2")) (EVar "body2"))))))
(DFunDef false "mapImplClause" ((PVar "g") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EVar "g") (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceId")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EVar "pats2")) (EVar "body2"))))))
(DTypeSig true "mapChildren" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapChildren" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "mapChildren" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EVar "g") (EVar "h"))) (EApp (EApp (EVar "map") (EVar "g")) (EVar "args"))) (EVar "site")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EApp (EVar "g") (EVar "rhs"))) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "mapBindBodies") (EVar "g"))) (EVar "binds"))) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EVar "g") (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "mapArm") (EVar "g"))) (EVar "arms"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "g") (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "mapArm") (EVar "g"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EVar "g") (EVar "c"))) (EApp (EVar "g") (EVar "t"))) (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EVar "g") (EVar "l"))) (EApp (EVar "g") (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EVar "g") (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "g")) (EVar "es"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EVar "g")) (EVar "es"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EVar "g"))) (EVar "fields"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EVar "g") (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EVar "g") (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EVar "g"))) (EVar "fields"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EVar "g") (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EVar "g"))) (EVar "fields"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EVar "g")) (EVar "es"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EVar "g") (EVar "lo"))) (EApp (EVar "g") (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EVar "g") (EVar "lo"))) (EApp (EVar "g") (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EApp (EVar "mapStmt") (EVar "g"))) (EVar "stmts"))))
(DFunDef false "mapChildren" (PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapChildren" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EVar "g") (EVar "e"))))
(DTypeSig false "mapBindBodies" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindBodies" ((PVar "g") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "mapClauseBody") (EVar "g"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "mapClauseBody" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "mapClauseBody" ((PVar "g") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EVar "g") (EVar "body"))))
(DTypeSig false "mapArm" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "mapArm" ((PVar "g") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "mapGuard") (EVar "g"))) (EVar "guards"))) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapArm" ((PVar "g") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "mapGuard") (EVar "g"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "mapGuard" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "mapGuard" ((PVar "g") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapGuard" ((PVar "g") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EVar "g") (EVar "e"))))
(DTypeSig false "mapStmt" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "mapStmt" ((PVar "g") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapStmt" ((PVar "g") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EVar "pat")) (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapStmt" ((PVar "g") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EVar "g") (EVar "e"))))
(DTypeSig false "mapField" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "mapField" ((PVar "g") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EVar "g") (EVar "e"))))
(DTypeSig true "foldKids" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CLit" PWild)) (EVar "acc"))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CVar" PWild PWild)) (EVar "acc"))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CApp" (PVar "h") (PVar "args") PWild)) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "h"))) (EVar "args")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "body")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CLet" PWild PWild (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "g") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "foldBindClauses") (EVar "g"))) (EVar "acc")) (EVar "binds"))) (EVar "body")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "foldArm") (EVar "g"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "foldArm") (EVar "g"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "e")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "l"))) (EVar "r")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "x")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EVar "acc")) (EVar "es")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EVar "acc")) (EVar "es")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "field")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "fieldExpr") (EVar "field"))))) (EVar "acc")) (EVar "fields")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "x")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "field")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "fieldExpr") (EVar "field"))))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "field")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "fieldExpr") (EVar "field"))))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EVar "acc")) (EVar "es")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "lo"))) (EVar "hi")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "lo"))) (EVar "hi")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "stmt")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "stmtExpr") (EVar "stmt"))))) (EVar "acc")) (EVar "stmts")))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CMethod" PWild PWild)) (EVar "acc"))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CDict" PWild PWild)) (EVar "acc"))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "e")))
(DTypeSig false "foldEach" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyVar "a")))))
(DFunDef false "foldEach" ((PVar "g") (PVar "acc0") (PVar "es0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "e") (PVar "es"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "e"))) (EVar "es"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "es0"))))
(DTypeSig true "foldBindBodies" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CBind") (TyVar "a")))))
(DFunDef false "foldBindBodies" ((PVar "f")) (EApp (EVar "foldBindClauses") (EApp (EVar "foldExpr") (EVar "f"))))
(DTypeSig false "foldBindClauses" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CBind") (TyVar "a")))))
(DFunDef false "foldBindClauses" ((PVar "g") (PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "clause")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "clauseBody") (EVar "clause"))))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "foldArm" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CArm") (TyVar "a")))))
(DFunDef false "foldArm" ((PVar "g") (PVar "acc") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "g") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "guard")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "guardExpr") (EVar "guard"))))) (EVar "acc")) (EVar "guards"))) (EVar "body")))
(DFunDef false "foldArm" ((PVar "g") (PVar "acc") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PVar "guard")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "guardExpr") (EVar "guard"))))) (EVar "acc")) (EVar "guards")))
(DTypeSig true "clauseBody" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBody" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig true "bindName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindName" ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "bindNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindNames" ((PVar "binds")) (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")))
(DTypeSig true "implName" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implName" ((PCon "CImplEntry" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "armChildren" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "armChildren" ((PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "guardExpr")) (EVar "guards")) (EListLit (EVar "body"))))
(DFunDef false "armChildren" ((PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EVar "map") (EVar "guardExpr")) (EVar "guards")))
(DTypeSig false "guardExpr" (TyFun (TyCon "CGuard") (TyCon "CExpr")))
(DFunDef false "guardExpr" ((PCon "CGBool" (PVar "e"))) (EVar "e"))
(DFunDef false "guardExpr" ((PCon "CGBind" PWild (PVar "e"))) (EVar "e"))
(DTypeSig true "stmtExpr" (TyFun (TyCon "CStmt") (TyCon "CExpr")))
(DFunDef false "stmtExpr" ((PCon "CSExpr" (PVar "e"))) (EVar "e"))
(DFunDef false "stmtExpr" ((PCon "CSLet" PWild PWild (PVar "e"))) (EVar "e"))
(DFunDef false "stmtExpr" ((PCon "CSAssign" PWild (PVar "e"))) (EVar "e"))
(DTypeSig true "fieldExpr" (TyFun (TyCon "CField") (TyCon "CExpr")))
(DFunDef false "fieldExpr" ((PCon "CField" PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig true "bindPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPats" ((PList) (PVar "scope")) (EVar "scope"))
(DFunDef false "bindPats" ((PCons (PVar "p") (PVar "rest")) (PVar "scope")) (EApp (EApp (EVar "bindPats") (EVar "rest")) (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "scope"))))
(DTypeSig true "bindPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPat" ((PCon "PVar" (PVar "x") PWild PWild) (PVar "scope")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "scope")))
(DFunDef false "bindPat" ((PCon "PWild") (PVar "scope")) (EVar "scope"))
(DFunDef false "bindPat" ((PVar "p") (PVar "scope")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "p"))) (EVar "scope")))
(DTypeSig true "freeNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeNames" ((PVar "params") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "scope") (PVar "seen") (PVar "e")) (EMatch (EApp (EVar "readName") (EVar "e")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBinOp "::" (EVar "x") (EVar "seen"))) (arm PWild () (EVar "seen"))))) (EApp (EApp (EVar "omFromNames") (EVar "params")) (EVar "omEmpty"))) (EListLit)) (EVar "body")))
(DTypeSig true "bindersAt" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindersAt" ((PCon "CLam" (PVar "pats") PWild)) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats")))
(DFunDef false "bindersAt" ((PCon "CLet" PWild (PVar "pat") PWild PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "bindersAt" ((PCon "CLetGroup" (PVar "binds") PWild)) (EBinOp "++" (EApp (EVar "bindNames") (EVar "binds")) (EApp (EApp (EVar "flatMap") (EVar "clauseBinders")) (EVar "binds"))))
(DFunDef false "bindersAt" ((PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EVar "armBinders")) (EVar "arms")))
(DFunDef false "bindersAt" ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "flatMap") (EVar "armBinders")) (EVar "arms")))
(DFunDef false "bindersAt" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "stmtBinders")) (EVar "stmts")))
(DFunDef false "bindersAt" (PWild) (EListLit))
(DTypeSig false "clauseBinders" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clauseBinders" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats")))) (EVar "clauses")))
(DTypeSig true "armBinders" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBinders" ((PCon "CArm" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DFunDef false "armBinders" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DTypeSig true "stmtBinders" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stmtBinders" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "stmtBinders" (PWild) (EListLit))
(DTypeSig true "readName" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "readName" ((PCon "CVar" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CMethod" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CDict" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" (PWild) (EVar "None"))
(DTypeSig true "foldExprScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))))))
(DFunDef false "foldExprScoped" ((PVar "f") (PVar "s") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "foldKidsScoped") (EVar "f")) (EVar "s")) (EApp (EApp (EApp (EVar "f") (EVar "s")) (EVar "acc")) (EVar "e"))) (EVar "e")))
(DTypeSig false "foldKidsScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))))))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "acc")) (EVar "body")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "inner")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "acc")) (EVar "rhs"))) (EVar "body")))))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoLet false false (PVar "clauses") (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" PWild (PVar "cs") PWild PWild)) (EVar "cs"))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "inner")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc'") (PCon "CClause" (PVar "pats") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "inner"))) (EVar "acc'")) (EVar "rhs")))) (EVar "acc")) (EVar "clauses"))) (EVar "body")))))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "foldArmScoped") (EVar "f")) (EVar "s"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "foldArmScoped") (EVar "f")) (EVar "s"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "foldStmtsScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "stmts")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "foldKids") (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s"))) (EVar "acc")) (EVar "e")))
(DTypeSig false "foldArmScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CArm") (TyVar "a"))))))
(DFunDef false "foldArmScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "acc2") (PVar "inner")) (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "acc")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "inner")) (EVar "acc2")) (EVar "body")))))
(DFunDef false "foldArmScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "acc")) (EVar "guards"))))
(DTypeSig false "foldGuardsScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyVar "a") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "foldGuardsScoped" (PWild (PVar "s") (PVar "acc") (PList)) (ETuple (EVar "acc") (EVar "s")))
(DFunDef false "foldGuardsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DFunDef false "foldGuardsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "s"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "foldStmtsScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyVar "a"))))))
(DFunDef false "foldStmtsScoped" (PWild PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "foldStmtsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldStmtsScoped") (EVar "f")) (EVar "inner")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "acc")) (EVar "e"))) (EVar "rest")))))
(DFunDef false "foldStmtsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PVar "stmt") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "foldStmtsScoped") (EVar "f")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EApp (EVar "stmtExpr") (EVar "stmt")))) (EVar "rest")))
(DTypeSig false "scopedBind" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "scopedBind" ((PVar "f") (PVar "s")) (EApp (EVar "mapBindClauses") (EApp (EApp (EVar "scopedClause") (EVar "f")) (EVar "s"))))
(DTypeSig false "scopedClause" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "scopedClause" ((PVar "f") (PVar "s") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DTypeSig false "scopedImpl" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "scopedImpl" ((PVar "f")) (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "mapChildrenScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "h"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "args"))) (EVar "site")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EApp (EVar "scopedBind") (EVar "f")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "scopedArm") (EVar "f")) (EVar "s"))) (EVar "arms"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "scopedArm") (EVar "f")) (EVar "s"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "c"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "t"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "l"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "s")) (EVar "stmts"))))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))))
(DTypeSig false "scopedArm" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "scopedArm" ((PVar "f") (PVar "s") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guards2") (PVar "inner")) (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "scopedArm" ((PVar "f") (PVar "s") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards")))) (EVar "owner")))
(DTypeSig false "scopedGuards" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "scopedGuards" (PWild (PVar "s") (PList)) (ETuple (EListLit) (EVar "s")))
(DFunDef false "scopedGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EVar "s")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DFunDef false "scopedGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "p"))) (EVar "s"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DTypeSig false "scopedStmts" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "scopedStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "scopedStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "scopedStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "scopedStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "e"))) (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "inner")) (EVar "rest"))))))
(DTypeSig true "renameBinders" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "renameBinders" ((PVar "f") (PVar "e")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "omEmpty")) (EVar "e")))
(DTypeSig true "renameProgramBinders" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "renameProgramBinders" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EApp (EVar "renameBind") (EVar "f")) (EVar "omEmpty"))) (EApp (EVar "renameImpl") (EVar "f"))))
(DTypeSig false "renamed" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renamed" ((PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EVar "f") (EVar "x"))))
(DTypeSig false "renameOcc" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "renameOcc" ((PVar "f") (PVar "s") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "s")) (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "x")) (EVar "x")))
(DTypeSig false "renamePat" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PVar" (PVar "x") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EVar "PVar") (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "x"))) (EVar "loc")) (EVar "bid")))
(DFunDef false "renamePat" ((PVar "f") (PCon "PAs" (PVar "x") (PVar "loc") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "x"))) (EVar "loc")) (EVar "bid")) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "a"))) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "b"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "renameRecField") (EVar "f"))) (EVar "fields"))) (EVar "open")))
(DFunDef false "renamePat" ((PVar "f") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p")))
(DFunDef false "renamePat" ((PVar "f") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p"))) (EVar "t")))
(DFunDef false "renamePat" (PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "renamePat" (PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "renamePat" (PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DTypeSig false "renameRecField" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "renameRecField" ((PVar "f") (PCon "RecPatField" (PVar "label") (PVar "loc") (PVar "bid") (PCon "None"))) (EMatch (EApp (EVar "f") (EVar "label")) (arm (PCon "Some" (PVar "y")) () (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "loc")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "PVar") (EVar "y")) (EVar "loc")) (EVar "bid"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "loc")) (EVar "bid")) (EVar "None")))))
(DFunDef false "renameRecField" ((PVar "f") (PCon "RecPatField" (PVar "label") (PVar "loc") (PVar "bid") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "loc")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p")))))
(DTypeSig false "renameBind" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "renameBind" ((PVar "f") (PVar "s")) (EApp (EVar "mapBindClauses") (EApp (EApp (EVar "renameClause") (EVar "f")) (EVar "s"))))
(DTypeSig false "renameClause" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "renameClause" ((PVar "f") (PVar "s") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DTypeSig false "renameImpl" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "renameImpl" ((PVar "f")) (EApp (EVar "mapImplClause") (ELam ((PVar "pats") (PVar "body")) (ETuple (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "pats")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))))
(DTypeSig false "renameIn" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "renameIn" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EApp (EApp (EApp (EVar "renameOcc") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "addr")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "h"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "args"))) (EVar "site")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EApp (EApp (EVar "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (ELam ((PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "n"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameClause") (EVar "f")) (EVar "inner"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))) (EVar "binds"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameArm") (EVar "f")) (EVar "s"))) (EVar "arms"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameArm") (EVar "f")) (EVar "s"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "c"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "t"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "l"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "s")) (EVar "stmts"))))
(DFunDef false "renameIn" (PWild PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EApp (EApp (EApp (EVar "renameOcc") (EVar "f")) (EVar "s")) (EVar "name"))) (EVar "rs")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))))
(DTypeSig false "renameArm" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "renameArm" ((PVar "f") (PVar "s") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guards2") (PVar "inner")) (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EVar "guards2")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "renameArm" ((PVar "f") (PVar "s") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards")))) (EVar "owner")))
(DTypeSig false "renameGuards" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "renameGuards" (PWild (PVar "s") (PList)) (ETuple (EListLit) (EVar "s")))
(DFunDef false "renameGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EVar "s")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DFunDef false "renameGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "p"))) (EVar "s"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DTypeSig false "renameStmts" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "renameStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "renameStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "renameStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EApp (EApp (EApp (EVar "renameOcc") (EVar "f")) (EVar "s")) (EVar "x"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "renameStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "e"))) (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "inner")) (EVar "rest"))))))
(DTypeSig true "readsFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "readsFallthrough" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EVar "isFallthrough") (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "isFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" (PWild) (EVar "False"))
(DTypeSig true "spineOf" (TyFun (TyCon "CExpr") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "spineOf" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "inner")) (EApp (EVar "spineOf") (EVar "f"))) (DoExpr (ETuple (EVar "hd") (EBinOp "++" (EVar "inner") (EVar "args"))))))
(DFunDef false "spineOf" ((PVar "e")) (ETuple (EVar "e") (EListLit)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("frontend" "ast") "A"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "RecPatField" true) (mem "BinderId" false) (mem "patBindings" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "lenKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true))))
(DTypeSig true "rewriteExpr" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "rewriteExpr" ((PVar "f") (PVar "e")) (EApp (EVar "f") (EApp (EApp (EVar "mapChildren") (EApp (EVar "rewriteExpr") (EVar "f"))) (EVar "e"))))
(DTypeSig true "rewriteProgram" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgram" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EVar "mapBindBodies") (EApp (EVar "rewriteExpr") (EVar "f")))) (EApp (EVar "rewriteImpl") (EVar "f"))))
(DTypeSig false "mapProgram" (TyFun (TyFun (TyCon "CBind") (TyCon "CBind")) (TyFun (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "mapProgram" ((PVar "fb") (PVar "fi") (PCon "CProgram" (PVar "binds") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EVar "fb")) (EVar "binds"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EVar "fi")) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "mapBindClauses" (TyFun (TyFun (TyCon "CClause") (TyCon "CClause")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindClauses" ((PVar "g") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig true "rewriteExprScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "rewriteExprScoped" ((PVar "f") (PVar "s") (PVar "e")) (EApp (EApp (EVar "f") (EVar "s")) (EApp (EApp (EApp (EVar "mapChildrenScoped") (EVar "f")) (EVar "s")) (EVar "e"))))
(DTypeSig true "rewriteProgramScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgramScoped" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EApp (EVar "scopedBind") (EVar "f")) (EVar "omEmpty"))) (EApp (EVar "scopedImpl") (EVar "f"))))
(DTypeSig true "mapBodies" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "mapBodies" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EVar "mapBindClauses") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "f") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))) (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EVar "f") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))))
(DTypeSig true "mapOwnedBodies" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "mapOwnedBodies" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") PWild PWild PWild) () (EApp (EApp (EVar "mapBindClauses") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "f") (EVar "name")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "b")))))) (ELam ((PVar "ent")) (EApp (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "f") (EApp (EVar "entryOwnerWord") (EVar "ent"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))) (EVar "ent")))))
(DTypeSig false "entryOwnerWord" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryOwnerWord" ((PCon "CImplEntry" (PVar "method") PWild PWild (PCon "CImplTagged" PWild (PVar "key") (PVar "iface") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "iface")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "key")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DFunDef false "entryOwnerWord" ((PCon "CImplEntry" (PVar "method") PWild PWild (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "iface")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "tag")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "key")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig true "foldExpr" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))))
(DFunDef false "foldExpr" ((PVar "f") (PVar "acc0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "foldKids") (EVar "go")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "e"))) (EVar "e"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "e0"))))
(DTypeSig true "nodeCount" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "nodeCount" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig true "isLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig true "patBinders" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patBinders" ((PVar "p")) (EApp (EVar "patBindings") (EVar "p")))
(DTypeSig true "patBinderIds" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "patBinderIds" ((PVar "p")) (EApp (EVar "A.patBinders") (EVar "p")))
(DTypeSig true "guardBinders" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBinders" ((PCon "CGBind" (PVar "p") PWild)) (EApp (EVar "patBinders") (EVar "p")))
(DFunDef false "guardBinders" ((PCon "CGBool" PWild)) (EListLit))
(DTypeSig false "rewriteImpl" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "rewriteImpl" ((PVar "f")) (EApp (EVar "mapImplBody") (ELam (PWild (PVar "body")) (EApp (EApp (EVar "rewriteExpr") (EVar "f")) (EVar "body")))))
(DTypeSig false "mapImplBody" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapImplBody" ((PVar "g")) (EApp (EVar "mapImplClause") (ELam ((PVar "pats") (PVar "body")) (ETuple (EVar "pats") (EApp (EApp (EVar "g") (EVar "pats")) (EVar "body"))))))
(DTypeSig false "mapImplClause" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapImplClause" ((PVar "g") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EVar "g") (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EVar "pats2")) (EVar "body2"))))))
(DFunDef false "mapImplClause" ((PVar "g") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EVar "g") (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceId")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EVar "pats2")) (EVar "body2"))))))
(DTypeSig true "mapChildren" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapChildren" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "mapChildren" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EVar "g") (EVar "h"))) (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "args"))) (EVar "site")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EApp (EVar "g") (EVar "rhs"))) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBindBodies") (EVar "g"))) (EVar "binds"))) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EVar "g") (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapArm") (EVar "g"))) (EVar "arms"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "g") (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapArm") (EVar "g"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EVar "g") (EVar "c"))) (EApp (EVar "g") (EVar "t"))) (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EVar "g") (EVar "l"))) (EApp (EVar "g") (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EVar "g") (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "es"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "es"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EVar "g"))) (EVar "fields"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EVar "g") (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EVar "g") (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EVar "g"))) (EVar "fields"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EVar "g") (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EVar "g"))) (EVar "fields"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "es"))))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EVar "g") (EVar "lo"))) (EApp (EVar "g") (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EVar "g") (EVar "lo"))) (EApp (EVar "g") (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapStmt") (EVar "g"))) (EVar "stmts"))))
(DFunDef false "mapChildren" (PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapChildren" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "mapChildren" ((PVar "g") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EVar "g") (EVar "e"))))
(DTypeSig false "mapBindBodies" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindBodies" ((PVar "g") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapClauseBody") (EVar "g"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "mapClauseBody" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "mapClauseBody" ((PVar "g") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EVar "g") (EVar "body"))))
(DTypeSig false "mapArm" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "mapArm" ((PVar "g") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuard") (EVar "g"))) (EVar "guards"))) (EApp (EVar "g") (EVar "body"))))
(DFunDef false "mapArm" ((PVar "g") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuard") (EVar "g"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "mapGuard" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "mapGuard" ((PVar "g") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapGuard" ((PVar "g") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EVar "g") (EVar "e"))))
(DTypeSig false "mapStmt" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "mapStmt" ((PVar "g") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapStmt" ((PVar "g") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EVar "pat")) (EApp (EVar "g") (EVar "e"))))
(DFunDef false "mapStmt" ((PVar "g") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EVar "g") (EVar "e"))))
(DTypeSig false "mapField" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "mapField" ((PVar "g") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EVar "g") (EVar "e"))))
(DTypeSig true "foldKids" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CLit" PWild)) (EVar "acc"))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CVar" PWild PWild)) (EVar "acc"))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CApp" (PVar "h") (PVar "args") PWild)) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "h"))) (EVar "args")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "body")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CLet" PWild PWild (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "g") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "foldBindClauses") (EVar "g"))) (EVar "acc")) (EVar "binds"))) (EVar "body")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "foldArm") (EVar "g"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "foldArm") (EVar "g"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "e")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "l"))) (EVar "r")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "x")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EVar "acc")) (EVar "es")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EVar "acc")) (EVar "es")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "field")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "fieldExpr") (EVar "field"))))) (EVar "acc")) (EVar "fields")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "x")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "field")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "fieldExpr") (EVar "field"))))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "field")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "fieldExpr") (EVar "field"))))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "foldEach") (EVar "g")) (EVar "acc")) (EVar "es")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "lo"))) (EVar "hi")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "g") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "lo"))) (EVar "hi")))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "stmt")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "stmtExpr") (EVar "stmt"))))) (EVar "acc")) (EVar "stmts")))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CMethod" PWild PWild)) (EVar "acc"))
(DFunDef false "foldKids" (PWild (PVar "acc") (PCon "CDict" PWild PWild)) (EVar "acc"))
(DFunDef false "foldKids" ((PVar "g") (PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "g") (EVar "acc")) (EVar "e")))
(DTypeSig false "foldEach" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyVar "a")))))
(DFunDef false "foldEach" ((PVar "g") (PVar "acc0") (PVar "es0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "e") (PVar "es"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "g") (EVar "acc")) (EVar "e"))) (EVar "es"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "es0"))))
(DTypeSig true "foldBindBodies" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CBind") (TyVar "a")))))
(DFunDef false "foldBindBodies" ((PVar "f")) (EApp (EVar "foldBindClauses") (EApp (EVar "foldExpr") (EVar "f"))))
(DTypeSig false "foldBindClauses" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CBind") (TyVar "a")))))
(DFunDef false "foldBindClauses" ((PVar "g") (PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "clause")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "clauseBody") (EVar "clause"))))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "foldArm" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "CArm") (TyVar "a")))))
(DFunDef false "foldArm" ((PVar "g") (PVar "acc") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "g") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "guard")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "guardExpr") (EDictApp "guard"))))) (EVar "acc")) (EVar "guards"))) (EVar "body")))
(DFunDef false "foldArm" ((PVar "g") (PVar "acc") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PVar "guard")) (EApp (EApp (EVar "g") (EVar "acc'")) (EApp (EVar "guardExpr") (EDictApp "guard"))))) (EVar "acc")) (EVar "guards")))
(DTypeSig true "clauseBody" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBody" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig true "bindName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindName" ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "bindNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindNames" ((PVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")))
(DTypeSig true "implName" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implName" ((PCon "CImplEntry" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "armChildren" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "armChildren" ((PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "guardExpr")) (EVar "guards")) (EListLit (EVar "body"))))
(DFunDef false "armChildren" ((PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EMethodRef "map") (EVar "guardExpr")) (EVar "guards")))
(DTypeSig false "guardExpr" (TyFun (TyCon "CGuard") (TyCon "CExpr")))
(DFunDef false "guardExpr" ((PCon "CGBool" (PVar "e"))) (EVar "e"))
(DFunDef false "guardExpr" ((PCon "CGBind" PWild (PVar "e"))) (EVar "e"))
(DTypeSig true "stmtExpr" (TyFun (TyCon "CStmt") (TyCon "CExpr")))
(DFunDef false "stmtExpr" ((PCon "CSExpr" (PVar "e"))) (EVar "e"))
(DFunDef false "stmtExpr" ((PCon "CSLet" PWild PWild (PVar "e"))) (EVar "e"))
(DFunDef false "stmtExpr" ((PCon "CSAssign" PWild (PVar "e"))) (EVar "e"))
(DTypeSig true "fieldExpr" (TyFun (TyCon "CField") (TyCon "CExpr")))
(DFunDef false "fieldExpr" ((PCon "CField" PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig true "bindPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPats" ((PList) (PVar "scope")) (EVar "scope"))
(DFunDef false "bindPats" ((PCons (PVar "p") (PVar "rest")) (PVar "scope")) (EApp (EApp (EVar "bindPats") (EVar "rest")) (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "scope"))))
(DTypeSig true "bindPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPat" ((PCon "PVar" (PVar "x") PWild PWild) (PVar "scope")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "scope")))
(DFunDef false "bindPat" ((PCon "PWild") (PVar "scope")) (EVar "scope"))
(DFunDef false "bindPat" ((PVar "p") (PVar "scope")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBinders") (EVar "p"))) (EVar "scope")))
(DTypeSig true "freeNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeNames" ((PVar "params") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "scope") (PVar "seen") (PVar "e")) (EMatch (EApp (EVar "readName") (EVar "e")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBinOp "::" (EVar "x") (EVar "seen"))) (arm PWild () (EVar "seen"))))) (EApp (EApp (EVar "omFromNames") (EVar "params")) (EVar "omEmpty"))) (EListLit)) (EVar "body")))
(DTypeSig true "bindersAt" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindersAt" ((PCon "CLam" (PVar "pats") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats")))
(DFunDef false "bindersAt" ((PCon "CLet" PWild (PVar "pat") PWild PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "bindersAt" ((PCon "CLetGroup" (PVar "binds") PWild)) (EBinOp "++" (EApp (EVar "bindNames") (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (EVar "clauseBinders")) (EVar "binds"))))
(DFunDef false "bindersAt" ((PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EVar "armBinders")) (EVar "arms")))
(DFunDef false "bindersAt" ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "armBinders")) (EVar "arms")))
(DFunDef false "bindersAt" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "stmtBinders")) (EVar "stmts")))
(DFunDef false "bindersAt" (PWild) (EListLit))
(DTypeSig false "clauseBinders" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clauseBinders" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats")))) (EVar "clauses")))
(DTypeSig true "armBinders" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBinders" ((PCon "CArm" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DFunDef false "armBinders" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DTypeSig true "stmtBinders" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stmtBinders" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "stmtBinders" (PWild) (EListLit))
(DTypeSig true "readName" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "readName" ((PCon "CVar" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CMethod" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CDict" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" (PWild) (EVar "None"))
(DTypeSig true "foldExprScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))))))
(DFunDef false "foldExprScoped" ((PVar "f") (PVar "s") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "foldKidsScoped") (EVar "f")) (EVar "s")) (EApp (EApp (EApp (EVar "f") (EVar "s")) (EVar "acc")) (EVar "e"))) (EVar "e")))
(DTypeSig false "foldKidsScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))))))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "acc")) (EVar "body")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "inner")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "acc")) (EVar "rhs"))) (EVar "body")))))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoLet false false (PVar "clauses") (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" PWild (PVar "cs") PWild PWild)) (EVar "cs"))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "inner")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc'") (PCon "CClause" (PVar "pats") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "inner"))) (EVar "acc'")) (EVar "rhs")))) (EVar "acc")) (EVar "clauses"))) (EVar "body")))))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "foldArmScoped") (EVar "f")) (EVar "s"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "foldArmScoped") (EVar "f")) (EVar "s"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "foldStmtsScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "stmts")))
(DFunDef false "foldKidsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "foldKids") (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s"))) (EVar "acc")) (EVar "e")))
(DTypeSig false "foldArmScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CArm") (TyVar "a"))))))
(DFunDef false "foldArmScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "acc2") (PVar "inner")) (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "acc")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "inner")) (EVar "acc2")) (EVar "body")))))
(DFunDef false "foldArmScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "acc")) (EVar "guards"))))
(DTypeSig false "foldGuardsScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyVar "a") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "foldGuardsScoped" (PWild (PVar "s") (PVar "acc") (PList)) (ETuple (EVar "acc") (EVar "s")))
(DFunDef false "foldGuardsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DFunDef false "foldGuardsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "foldGuardsScoped") (EVar "f")) (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "s"))) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "foldStmtsScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyVar "a"))))))
(DFunDef false "foldStmtsScoped" (PWild PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "foldStmtsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldStmtsScoped") (EVar "f")) (EVar "inner")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "acc")) (EVar "e"))) (EVar "rest")))))
(DFunDef false "foldStmtsScoped" ((PVar "f") (PVar "s") (PVar "acc") (PCons (PVar "stmt") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "foldStmtsScoped") (EVar "f")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "f")) (EVar "s")) (EVar "acc")) (EApp (EVar "stmtExpr") (EVar "stmt")))) (EVar "rest")))
(DTypeSig false "scopedBind" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "scopedBind" ((PVar "f") (PVar "s")) (EApp (EVar "mapBindClauses") (EApp (EApp (EVar "scopedClause") (EVar "f")) (EVar "s"))))
(DTypeSig false "scopedClause" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "scopedClause" ((PVar "f") (PVar "s") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DTypeSig false "scopedImpl" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "scopedImpl" ((PVar "f")) (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "mapChildrenScoped" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "h"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "args"))) (EVar "site")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "scopedBind") (EVar "f")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "scopedArm") (EVar "f")) (EVar "s"))) (EVar "arms"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "scopedArm") (EVar "f")) (EVar "s"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "c"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "t"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "l"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "s")) (EVar "stmts"))))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapChildrenScoped" (PWild PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "mapChildrenScoped" ((PVar "f") (PVar "s") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))))
(DTypeSig false "scopedArm" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "scopedArm" ((PVar "f") (PVar "s") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guards2") (PVar "inner")) (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "scopedArm" ((PVar "f") (PVar "s") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards")))) (EVar "owner")))
(DTypeSig false "scopedGuards" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "scopedGuards" (PWild (PVar "s") (PList)) (ETuple (EListLit) (EVar "s")))
(DFunDef false "scopedGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EVar "s")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DFunDef false "scopedGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "scopedGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "p"))) (EVar "s"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DTypeSig false "scopedStmts" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "scopedStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "scopedStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "scopedStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "scopedStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "e"))) (EApp (EApp (EApp (EVar "scopedStmts") (EVar "f")) (EVar "inner")) (EVar "rest"))))))
(DTypeSig true "renameBinders" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "renameBinders" ((PVar "f") (PVar "e")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "omEmpty")) (EVar "e")))
(DTypeSig true "renameProgramBinders" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "renameProgramBinders" ((PVar "f")) (EApp (EApp (EVar "mapProgram") (EApp (EApp (EVar "renameBind") (EVar "f")) (EVar "omEmpty"))) (EApp (EVar "renameImpl") (EVar "f"))))
(DTypeSig false "renamed" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renamed" ((PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EVar "f") (EVar "x"))))
(DTypeSig false "renameOcc" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "renameOcc" ((PVar "f") (PVar "s") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "s")) (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "x")) (EVar "x")))
(DTypeSig false "renamePat" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PVar" (PVar "x") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EVar "PVar") (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "x"))) (EVar "loc")) (EVar "bid")))
(DFunDef false "renamePat" ((PVar "f") (PCon "PAs" (PVar "x") (PVar "loc") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "x"))) (EVar "loc")) (EVar "bid")) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "a"))) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "b"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "ps"))))
(DFunDef false "renamePat" ((PVar "f") (PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameRecField") (EVar "f"))) (EVar "fields"))) (EVar "open")))
(DFunDef false "renamePat" ((PVar "f") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p")))
(DFunDef false "renamePat" ((PVar "f") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p"))) (EVar "t")))
(DFunDef false "renamePat" (PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "renamePat" (PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "renamePat" (PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DTypeSig false "renameRecField" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "renameRecField" ((PVar "f") (PCon "RecPatField" (PVar "label") (PVar "loc") (PVar "bid") (PCon "None"))) (EMatch (EApp (EVar "f") (EVar "label")) (arm (PCon "Some" (PVar "y")) () (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "loc")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "PVar") (EVar "y")) (EVar "loc")) (EVar "bid"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "loc")) (EVar "bid")) (EVar "None")))))
(DFunDef false "renameRecField" ((PVar "f") (PCon "RecPatField" (PVar "label") (PVar "loc") (PVar "bid") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "loc")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p")))))
(DTypeSig false "renameBind" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "renameBind" ((PVar "f") (PVar "s")) (EApp (EVar "mapBindClauses") (EApp (EApp (EVar "renameClause") (EVar "f")) (EVar "s"))))
(DTypeSig false "renameClause" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "renameClause" ((PVar "f") (PVar "s") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DTypeSig false "renameImpl" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "renameImpl" ((PVar "f")) (EApp (EVar "mapImplClause") (ELam ((PVar "pats") (PVar "body")) (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "pats")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))))
(DTypeSig false "renameIn" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "renameIn" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EApp (EApp (EApp (EVar "renameOcc") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "addr")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "h"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "args"))) (EVar "site")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EApp (EApp (EMethodRef "map") (EApp (EVar "renamePat") (EVar "f"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (ELam ((PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EApp (EApp (EVar "renamed") (EVar "f")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameClause") (EVar "f")) (EVar "inner"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))) (EVar "binds"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameArm") (EVar "f")) (EVar "s"))) (EVar "arms"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameArm") (EVar "f")) (EVar "s"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "c"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "t"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "l"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")))) (EVar "fields"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s"))) (EVar "es"))))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "s")) (EVar "stmts"))))
(DFunDef false "renameIn" (PWild PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EApp (EApp (EApp (EVar "renameOcc") (EVar "f")) (EVar "s")) (EVar "name"))) (EVar "rs")))
(DFunDef false "renameIn" ((PVar "f") (PVar "s") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))))
(DTypeSig false "renameArm" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "renameArm" ((PVar "f") (PVar "s") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guards2") (PVar "inner")) (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EVar "guards2")) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "renameArm" ((PVar "f") (PVar "s") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards")))) (EVar "owner")))
(DTypeSig false "renameGuards" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "renameGuards" (PWild (PVar "s") (PList)) (ETuple (EListLit) (EVar "s")))
(DFunDef false "renameGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EVar "s")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DFunDef false "renameGuards" ((PVar "f") (PVar "s") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "renameGuards") (EVar "f")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "p"))) (EVar "s"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "p"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DTypeSig false "renameStmts" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "renameStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "renameStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "renameStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EApp (EApp (EApp (EVar "renameOcc") (EVar "f")) (EVar "s")) (EVar "x"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "s")) (EVar "rest"))))
(DFunDef false "renameStmts" ((PVar "f") (PVar "s") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EApp (EApp (EVar "renamePat") (EVar "f")) (EVar "pat"))) (EApp (EApp (EApp (EVar "renameIn") (EVar "f")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "e"))) (EApp (EApp (EApp (EVar "renameStmts") (EVar "f")) (EVar "inner")) (EVar "rest"))))))
(DTypeSig true "readsFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "readsFallthrough" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EVar "isFallthrough") (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "isFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" (PWild) (EVar "False"))
(DTypeSig true "spineOf" (TyFun (TyCon "CExpr") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "spineOf" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "inner")) (EApp (EVar "spineOf") (EVar "f"))) (DoExpr (ETuple (EVar "hd") (EBinOp "++" (EVar "inner") (EVar "args"))))))
(DFunDef false "spineOf" ((PVar "e")) (ETuple (EVar "e") (EListLit)))
