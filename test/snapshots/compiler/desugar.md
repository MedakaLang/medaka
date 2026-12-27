# META
source_lines=1879
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted desugar stage.  Lowers surface
-- sugar (guards, sections, string interpolation, do-blocks,
-- `?`, record puns, `deriving`, interface defaults) into the core AST.  Runs
-- after the parser, before resolve — purely syntactic, no type info.
--
-- The reference desugarer runs eight passes in a fixed order; this file
-- ports them incrementally.  `mapExpr`/`mapDecl` are the shared bottom-up
-- traversal engine (mirror of the reference traversal): a rewrite `f` is applied
-- post-order (children first, then the node).

import support.stage_count.{stageBump}
import frontend.import_qualifier.{bindUsedQualifiers}
import frontend.ast.{
  variantFieldTys,
  OpPlace(..),
  unwrittenOp,
  ImplSource(..),
  TyConOrigin(..),
  patHasAnnot,
  firstTyLoc,
  noDeclLoc,
  orElseLoc,
  bareDecl,
  declAttrs,
  stripLocE,
  stripLocP,
  placedPat,
  isPathThrough,
  noBinderId,
  unminted,
  BinderId(..),
  KindAnn(..),
  Lit(..),
  Ty(..),
  Constraint(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  Loc(..),
  InterpPart(..),
  GuardArm(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  Expr(..),
  UseMember(..),
  UsePath(..),
  qualifiedLocal,
  preludeAlias,
  preludeQualified,
  guardMiss,
  tyConBuiltin,
  tyConUnresolved,
  dImplUnresolved,
  requireUnresolved,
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
  Attr(..),
  Decl(..),
  DeriveRef(..),
  Route(..),
}
import support.util.{
  isEmptyL,
  listLen,
  joinWith,
  contains,
  allList,
  fallthroughName,
  sentinelExternName,
  setRefName,
  reverseL,
  lookupAssoc,
  preludeModuleId,
}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import frontend.ast_walk.{
  DeclBody(..),
  childExprs,
  declBodies,
  mapChildExprs,
  mapDeclBodies,
}
import string.{endsWith, startsWith, stripPrefix}

-- ── Bottom-up traversal engine (mirror of map_expr / map_decl) ────────────
-- `mapExpr f e` rewrites every subexpression of `e` with `f`, post-order: the
-- children are rewritten first, then `f` is applied to the rebuilt node.
export
mapExpr : (Expr -> Expr) -> Expr -> Expr
mapExpr f e =
  -- `go` closes over `f` once per traversal; `mapExpr f` per node would
  -- allocate a fresh partial application at every subexpression.
  let go x = f (mapChildExprs go x)
  go e

export
mapDecl : (Expr -> Expr) -> Decl -> Decl
mapDecl f = mapDeclBodies (mapExpr f)

-- exported: the method_marker stage reuses this bottom-up traversal engine
export
mapProg : (Expr -> Expr) -> List Decl -> List Decl
mapProg f prog = map (mapDecl f) prog

-- ── AST smart constructors (shared by the sugar + derive passes) ──────────
-- Tiny builders for the AST shapes that recur across this file's passes, so a
-- pass body reads as its intent rather than nested constructor boilerplate.

-- binary application of a named function: `f a b`
callBin : String -> Expr -> Expr -> Expr
callBin fn a b = EApp (EApp (EVar fn) a) b

-- A reference to the prelude's declaration of a name the sugar expands to.  It
-- reaches the prelude through the reserved alias `scopePreludeRefs` binds, so
-- a user binding of the same bare name cannot capture it.
preludeRef : String -> Expr
preludeRef n = EVar (preludeQualified n)

-- `f a b` where `f` is the prelude's declaration (`preludeRef`).
callPrelude : String -> Expr -> Expr -> Expr
callPrelude fn a b = EApp (EApp (preludeRef fn) a) b

-- binary operator, not yet resolved: `a <op> b`
-- An operator no operator token of the source spells.
binOp : String -> Expr -> Expr -> Expr
binOp op a b = EBinOp op a b unwrittenOp

-- The operator of a section, whose token is at [at].
sectionOp : Loc -> String -> Expr -> Expr -> Expr
sectionOp at op a b = EBinOp op a b (OpPlace at unminted)

-- an integer literal in EXPRESSION position.  `ENumLit`, never `ELit (LInt)` —
-- that is the shape the parser emits and the only one dictPass rewrites away.
intLit : Int -> Expr
intLit n = ENumLit n unminted ""

-- a derived impl head with the fixed pub / non-default / no-name shape;
-- applyDeriveParams rewrites tys + reqs afterwards for the type's params.
derivedImpl : String -> String -> List ImplMethod -> Decl
derivedImpl iface tyName methods =
  derivedAt
    None
    (dImplUnresolved True iface [tyConUnresolved tyName None] [] methods)

-- The generated impl [d] as the one the name at [loc] in a `deriving` clause asks for.
derivedAt : Option Loc -> Decl -> Decl
derivedAt loc (d@(DImpl { implOrigin = _ })) =
  DImpl { d | implSource = DerivedImpl loc }
derivedAt _ d = d

-- two-parameter impl method: `m a b = body`
binMethod : String -> String -> String -> Expr -> ImplMethod
binMethod m a b body = ImplMethod m [genPVar a, genPVar b] body

-- ── Pass: desugar_sugar (guards / function / sections / interpolation) ────
-- Applied bottom-up by mapProg.
rewriteSugar : Expr -> Expr
rewriteSugar (EGuards arms) = guardsToCore arms
rewriteSugar (ESection s) = sectionToCore None s
rewriteSugar (EStringInterp parts) = interpToCore parts
-- `x := e` (reference write) → `$setRef x e`, the unspellable twin of the
-- `setRef` extern.  Pure surface sugar: no dedicated typecheck/eval arm — the
-- application flows through the extern's signature (`Ref a -> a -> Unit`), so
-- a non-`Ref` LHS is a type error at the call site.
rewriteSugar (EBinOp ":=" lhs rhs _) = callBin setRefName lhs rhs
-- `a[i]` / `a.[i]` (read position) → `index a i` (Index interface dispatch).
rewriteSugar (EIndex a i) = callPrelude "index" a i
-- `a.[lo..hi]` / `a.[lo..=hi]` (slice) → `slice a lo hi'` (Slice interface
-- dispatch, #670), half-open: the inclusive `..=` form normalizes here to
-- `slice a lo (sliceInclusiveEnd hi)` (the prelude's `hi + 1`, which stops at
-- `intMaxBound` rather than overflowing) so the method itself stays a plain
-- 3-arg `[lo, hi)` (parallels `index`).  Routing through a constrained method
-- makes a non-container
-- receiver a check-time "no impl of Slice" error, where the old static-tag
-- lowering read a String/Int/[] through the Array rep (an S0 run≠build memory
-- fault).  Pure surface sugar: no dedicated typecheck/eval/lower arm survives
-- (they become dead — a stray post-desugar ESlice is a loud guard).
rewriteSugar (ESlice a lo hi incl) =
  let hiEx = if incl then EApp (preludeRef "sliceInclusiveEnd") hi else hi
  EApp (EApp (EApp (preludeRef "slice") a) lo) hiEx
rewriteSugar (lam@(ELam ps body)) =
  if any patHasAnnot ps then eraseLamAnnots ps body else lam
rewriteSugar (m@(EMatch e arms)) =
  if any armHasAnnot arms then eraseMatchAnnots e arms else m
rewriteSugar e = e

-- ── Pass: rewrite_assign_index (`a[i] := v` → `setIndex a i v`) ───────────
-- An indexed assignment must see its original left-hand side before the
-- index read is lowered. The remaining sugar inspects the rewritten children.
lowerSugar : Expr -> Expr
-- A section is lowered with the span it was written at, before the walk
-- reaches it bare.
lowerSugar (ELoc l (written@(ESection _))) =
  match mapChildExprs lowerSugar written
    ESection s => ELoc l (sectionToCore (Some l) s)
    other => ELoc l (rewriteSugar other)
lowerSugar e =
  rewriteSugar
    (mapChildExprs lowerSugar (shareUpdateBase (rewriteAssignIndex e)))

-- ── Pass: a dotted record update evaluates its base once ─────────────────
-- The parser expands `{ e | a.b = v }` to `{ e | a = { e.a | b = v } }`, which
-- copies `e`.  A base that is more than a name is bound first, and every copy
-- reads the binding.  A copy is told from an equal expression the user wrote by
-- its source position.
shareUpdateBase : Expr -> Expr
shareUpdateBase (e@(ERecordUpdate base fields r)) =
  if copiesBase base fields then
    let name = updateBaseVar base
    letBase base (ERecordUpdate name (map (rebaseField base name) fields) r)
  else
    e
shareUpdateBase (e@(EVariantUpdate c org base fields)) =
  if copiesBase base fields then
    let name = updateBaseVar base
    letBase
      base
      (EVariantUpdate c org name (map (rebaseField base name) fields))
  else
    e
shareUpdateBase e = e

letBase : Expr -> Expr -> Expr
letBase base body =
  ELet noDeclLoc False (PVar updateBaseName noDeclLoc noBinderId) base body

updateBaseName : String
updateBaseName = genName "upd" "base"

-- The binding read at the base's own position, where a message points.
updateBaseVar : Expr -> Expr
updateBaseVar (ELoc loc _) = ELoc loc (EVar updateBaseName)
updateBaseVar _ = EVar updateBaseName

copiesBase : Expr -> List FieldAssign -> Bool
copiesBase base fields =
  not (isNamePath base) && any (isPathThrough base) fields

-- A path that may read a `Ref` is not one: an override can write the `Ref`
-- between two reads of the path.
isNamePath : Expr -> Bool
isNamePath e = match stripLocE e
  EVar _ => True
  EFieldAccess _ "value" _ => False
  EFieldAccess inner _ _ => isNamePath inner
  _ => False

-- Every copy of `base` on the path, at each depth, becomes `name`.
rebaseField : Expr -> Expr -> FieldAssign -> FieldAssign
rebaseField base name field =
  if isPathThrough base field then rebasePath name field else field

rebasePath : Expr -> FieldAssign -> FieldAssign
rebasePath name (FieldAssign f (ERecordUpdate (access@(EFieldAccess _ step ev)) inner r)) =
  let access2 = EFieldAccess name step ev
  FieldAssign
    f
    (ERecordUpdate access2 (map (rebaseField access access2) inner) r)
rebasePath _ field = field

rewriteAssignIndex : Expr -> Expr
rewriteAssignIndex (EBinOp ":=" lhs v r) =
  assignIndexLhs (stripLocE lhs) lhs v r
rewriteAssignIndex e = e

assignIndexLhs : Expr -> Expr -> Expr -> OpPlace -> Expr
assignIndexLhs (EIndex a i) _ v _ = EApp (callPrelude "setIndex" a i) v
assignIndexLhs _ lhs v r = EBinOp ":=" lhs v r

-- guard arms → nested if/match, terminated by the fall-through sentinel call (fold_right)
guardsToCore : List GuardArm -> Expr
guardsToCore [] = fallthrough
guardsToCore ((GuardArm quals body) :: rest) =
  armChain quals body (guardsToCore rest)

fallthrough : Expr
fallthrough = EApp (EVar fallthroughName) (ELit LUnit)

-- `els` appears once, so a run of arms grows as the arms do.  A guard-bind keeps
-- the qualifiers after it on its match arm: one that fails under an or-pattern
-- re-tries the next alternative, and `els` stays outside the pattern's scope,
-- where a binder spelling a name free in it would capture it.
armChain : List Guard -> Expr -> Expr -> Expr
armChain [] body _ = body
armChain ((GBind p e) :: qs) body els =
  eraseMatchAnnots e [Arm p qs body, Arm guardMiss [] els]
armChain quals body els = match allConditions quals
  Some conditions => EIf (andAll conditions) body els
  None =>
    eraseMatchAnnots (ELit LUnit) [Arm PWild quals body, Arm guardMiss [] els]

allConditions : List Guard -> Option (List Expr)
allConditions quals = traverse condition quals

condition : Guard -> Option Expr
condition (GBool e) = Some e
condition (GBind _ _) = None

-- ── Pattern annotations ───────────────────────────────────────────────────
-- `(p : T)` in a binding position is checked as the expression annotation
-- `(v : T)` on the value it binds, so resolve and typecheck judge the written
-- type exactly as they judge any other annotation: an unknown type, a kind
-- error and a mismatch are the same diagnostics.  The pattern becomes [p], with
-- `v` the name [p] binds the whole value to when it is a variable or an
-- as-pattern, and otherwise a fresh name taken by an as-pattern; the check is
-- `let _ = (v : T)` at the start of the code the binding scopes.

eraseLamAnnots : List Pat -> Expr -> Expr
eraseLamAnnots ps body =
  let (ps2, checks, _) = annotsOutOf ps 0
  ELam ps2 (annotChecks checks body)

eraseMatchAnnots : Expr -> List Arm -> Expr
eraseMatchAnnots e arms =
  if any armHasAnnot arms then
    EMatch e (map eraseArmAnnots arms)
  else
    EMatch e arms

armHasAnnot : Arm -> Bool
armHasAnnot (Arm p gs _) = patHasAnnot p || any guardHasAnnot gs

guardHasAnnot : Guard -> Bool
guardHasAnnot (GBind p _) = patHasAnnot p
guardHasAnnot (GBool _) = False

-- A guard-bind's checks are a guard of their own right after it, so a later
-- guard reads the binder at its written type.
eraseArmAnnots : Arm -> Arm
eraseArmAnnots (Arm p gs body) =
  let (p2, checks, n) = annotsOut p 0
  Arm p2 (guardsAnnotsOut gs n) (annotChecks checks body)

guardsAnnotsOut : List Guard -> Int -> List Guard
guardsAnnotsOut [] _ = []
guardsAnnotsOut ((GBind p e) :: rest) n =
  if patHasAnnot p then
    let (p2, checks, n2) = annotsOut p n
    GBind p2 e :: annotGuard checks :: guardsAnnotsOut rest n2
  else
    GBind p e :: guardsAnnotsOut rest n
guardsAnnotsOut (g :: rest) n = g :: guardsAnnotsOut rest n

-- The fresh name with ordinal [n].  It holds three `$`, a character no
-- identifier can contain, so it never captures or shadows a user's name, and no
-- name a user writes is within the edit distance resolve's "did you mean"
-- searches (at most 2), so no diagnostic offers it.  Ordinals are distinct
-- within one binding position.  A nested position may reuse one; the name it
-- shadows was read only by a check that has already run.
annotName : Int -> String
annotName n = "$annot$" ++ intToString n ++ "$"

-- A binder desugar invents: `$<family>$<stem>`.  The leading `$` puts it out of
-- every user's reach (the argument of [annotName] holds for it too), and the
-- family (`sec` sections, `do` refutable binds, `der` derivers) keeps it apart
-- from `$annot$<n>$` and from another family's stems.
genName : String -> String -> String
genName family stem = "$\{family}$\{stem}"

-- The generated binders more than one site names: sections (`sec`), the
-- refutable do bind (`do`), and the deriving bodies (`der`).  One spelling per
-- binder, so a mistyped stem cannot silently mint a different name.
secA : String
secA = genName "sec" "a"

secB : String
secB = genName "sec" "b"

secS : String
secS = genName "sec" "s"

doX : String
doX = genName "do" "x"

derX : String
derX = genName "der" "x"

derY : String
derY = genName "der" "y"

derA : String
derA = genName "der" "a"

derB : String
derB = genName "der" "b"

derC : String
derC = genName "der" "c"

-- A pattern variable naming a binder desugar generates, with no source
-- location and no binder id yet.
genPVar : String -> Pat
genPVar name = PVar name (Loc "" 0 0 0 0) noBinderId

-- [p] without its annotations, the checks they leave in source order (each a
-- Unit expression to evaluate ahead of the scope), and the next fresh-name
-- ordinal.
annotsOut : Pat -> Int -> (Pat, List Expr, Int)
annotsOut (PAnn q t) n =
  let (q2, checks, n2) = annotsOut q n
  match q2
    PVar x at _ => (q2, checks ++ [annotCheck x at t], n2)
    PAs x at _ _ => (q2, checks ++ [annotCheck x at t], n2)
    _ =>
      let v = annotName n2
      (
        PAs v (Loc "" 0 0 0 0) noBinderId q2,
        checks ++ [annotCheck v noDeclLoc t],
        n2 + 1,
      )
annotsOut (PLoc l q) n =
  let (q2, checks, n2) = annotsOut q n
  (placedPat l q2, checks, n2)
annotsOut (PCon c org ps) n =
  let (ps2, checks, n2) = annotsOutOf ps n
  (PCon c org ps2, checks, n2)
annotsOut (PCons h tl) n =
  let (h2, c1, n1) = annotsOut h n
  let (t2, c2, n2) = annotsOut tl n1
  (PCons h2 t2, c1 ++ c2, n2)
annotsOut (PTuple ps) n =
  let (ps2, checks, n2) = annotsOutOf ps n
  (PTuple ps2, checks, n2)
annotsOut (PList ps) n =
  let (ps2, checks, n2) = annotsOutOf ps n
  (PList ps2, checks, n2)
annotsOut (PAs x l bid q) n =
  let (q2, checks, n2) = annotsOut q n
  (PAs x l bid q2, checks, n2)
annotsOut (POr ps) n =
  let (ps2, checks, n2) = annotsOutOf ps n
  if n2 == n then (POr ps2, checks, n2) else orAnnotsOut ps n
annotsOut (PRec c org fields open) n =
  let (fs2, checks, n2) = fieldAnnotsOut fields n
  (PRec c org fs2 open, checks, n2)
annotsOut p n = (p, [], n)

annotsOutOf : List Pat -> Int -> (List Pat, List Expr, Int)
annotsOutOf [] n = ([], [], n)
annotsOutOf (p :: ps) n =
  let (p2, c1, n1) = annotsOut p n
  let (ps2, c2, n2) = annotsOutOf ps n1
  (p2 :: ps2, c1 ++ c2, n2)

fieldAnnotsOut : List RecPatField -> Int -> (List RecPatField, List Expr, Int)
fieldAnnotsOut [] n = ([], [], n)
fieldAnnotsOut ((RecPatField k l bid (Some q)) :: rest) n =
  let (q2, c1, n1) = annotsOut q n
  let (rest2, c2, n2) = fieldAnnotsOut rest n1
  (RecPatField k l bid (Some q2) :: rest2, c1 ++ c2, n2)
fieldAnnotsOut (f :: rest) n =
  let (rest2, checks, n2) = fieldAnnotsOut rest n
  (f :: rest2, checks, n2)

-- An or-pattern whose annotations need a fresh name: one alternative alone
-- would bind it, and every alternative must bind the same names.  The whole
-- or-pattern binds its value to a fresh name instead, its alternatives lose
-- their annotations, and the check matches that value again, one arm per
-- annotated alternative with the user's names dropped.  Each arm's checks are
-- its guard and every arm is guarded, so no arm counts as covering another and
-- the closing `_` is neither unreachable nor missing.
orAnnotsOut : List Pat -> Int -> (Pat, List Expr, Int)
orAnnotsOut ps n =
  let v = annotName n
  let (arms, n2) = orCheckArms (filter patHasAnnot ps) (n + 1)
  let check = EMatch (EVar v) (arms ++ [Arm PWild [] (ELit LUnit)])
  (
    PAs v (Loc "" 0 0 0 0) noBinderId (POr (flatMap orAlternatives ps)),
    [check],
    n2,
  )

orCheckArms : List Pat -> Int -> (List Arm, Int)
orCheckArms [] n = ([], n)
orCheckArms (p :: ps) n =
  let (q, checks, n1) = annotsOut (dropBinders p) n
  let (arms, n2) = orCheckArms ps n1
  (Arm q [annotGuard checks] (ELit LUnit) :: arms, n2)

-- An alternative without its annotations, as the alternatives it stands for:
-- an annotated or-pattern alternative splices in its own.
orAlternatives : Pat -> List Pat
orAlternatives p = match stripLocP (dropAnnots p)
  POr qs => qs
  q => [q]

dropAnnots : Pat -> Pat
dropAnnots (PAnn q _) = dropAnnots q
dropAnnots (PCon c org ps) = PCon c org (map dropAnnots ps)
dropAnnots (PCons h tl) = PCons (dropAnnots h) (dropAnnots tl)
dropAnnots (PTuple ps) = PTuple (map dropAnnots ps)
dropAnnots (PList ps) = PList (map dropAnnots ps)
dropAnnots (PLoc l q) = PLoc l (dropAnnots q)
dropAnnots (PAs x l bid q) = PAs x l bid (dropAnnots q)
dropAnnots (POr ps) = POr (flatMap orAlternatives ps)
dropAnnots (PRec c org fields open) =
  PRec c org (map dropFieldAnnots fields) open
dropAnnots (p@(PVar _ _ _ | PWild | PLit _ | PRng _ _ _)) = p

dropFieldAnnots : RecPatField -> RecPatField
dropFieldAnnots (RecPatField k l bid (Some q)) =
  RecPatField k l bid (Some (dropAnnots q))
dropFieldAnnots f = f

-- [p] matching the same values and binding nothing; its annotations stay.
dropBinders : Pat -> Pat
dropBinders (PVar _ _ _) = PWild
dropBinders (PAs _ _ _ q) = dropBinders q
dropBinders (PLoc l q) = PLoc l (dropBinders q)
dropBinders (PAnn q t) = PAnn (dropBinders q) t
dropBinders (PCon c org ps) = PCon c org (map dropBinders ps)
dropBinders (PCons h tl) = PCons (dropBinders h) (dropBinders tl)
dropBinders (PTuple ps) = PTuple (map dropBinders ps)
dropBinders (PList ps) = PList (map dropBinders ps)
dropBinders (POr ps) = POr (map dropBinders ps)
dropBinders (PRec c org fields open) =
  PRec c org (map dropFieldBinders fields) open
dropBinders (p@(PWild | PLit _ | PRng _ _ _)) = p

dropFieldBinders : RecPatField -> RecPatField
dropFieldBinders (RecPatField k l _ (Some q)) =
  RecPatField k l noBinderId (Some (dropBinders q))
dropFieldBinders (RecPatField k l _ None) =
  RecPatField k l noBinderId (Some PWild)

-- `(v : T)`, located at its written type, or at the binder's own place [at] when
-- the type names no constructor to be located by.
annotCheck : String -> Loc -> Ty -> Expr
annotCheck v at t =
  let site =
    orElseLoc (firstTyLoc t) (if at == noDeclLoc then None else Some at)
  locatedAt site (EAnnot (locatedAt (map startOf site) (EVar v)) t)

-- `let _ = c` for each check, in order, ahead of [body].
annotChecks : List Expr -> Expr -> Expr
annotChecks [] body = body
annotChecks (check :: rest) body =
  ELet noDeclLoc False PWild check (annotChecks rest body)

annotGuard : List Expr -> Guard
annotGuard checks = GBool (annotChecks checks (ELit (LBool True)))

-- operator sections → lambdas.  An operand the section leaves out is the
-- lambda's parameter; its use takes the empty span at an end of the section's
-- [site], a span no written expression has.
sectionToCore : Option Loc -> Section -> Expr
sectionToCore site (SecBare op at) =
  ELam
    [
      genPVar secA,
      genPVar secB,
    ]
    (sectionOp
      at
      op
      (locatedAt (map startOf site) (EVar secA))
      (locatedAt (map endOf site) (EVar secB)))
sectionToCore site (SecRight op e at) =
  ELam
    [genPVar secS]
    (sectionOp at op (locatedAt (map startOf site) (EVar secS)) e)
sectionToCore site (SecLeft e op at) =
  ELam
    [genPVar secS]
    (sectionOp at op e (locatedAt (map endOf site) (EVar secS)))

-- The empty span where [loc] starts, and where it ends.
startOf : Loc -> Loc
startOf (Loc file line col _ _) = Loc file line col line col

endOf : Loc -> Loc
endOf (Loc file _ _ line col) = Loc file line col line col

-- `"a\{e}b"` → `"a" ++ display e ++ "b"` (left-associated `++`)
interpToCore : List InterpPart -> Expr
interpToCore parts = concatStrings (map interpPartToExpr parts)

interpPartToExpr : InterpPart -> Expr
interpPartToExpr (InterpStr s) = ELit (LString s)
interpPartToExpr (InterpExpr e) = EApp (preludeRef "display") e

concatStrings : List Expr -> Expr
concatStrings [] = ELit (LString "")
concatStrings [x] = x
concatStrings (first :: rest) = concatLeft first rest

concatLeft : Expr -> List Expr -> Expr
concatLeft acc [] = acc
concatLeft acc (e :: rest) = concatLeft (binOp "++" acc e) rest

-- ── Pass: lower_do_blocks (do-notation → andThen/pure chains) ─────────────
-- Only EDo is lowered; bare
-- EBlock survives (left for eval).
-- The parser refuses a field assignment anywhere and a block that ends in a
-- binding; a bare `x = e` it parses as a statement of any block, and resolve
-- refuses it, so its lowering keeps it where resolve looks (`lowerDo`).
-- EDo's Bool selects the method pair: `do` lowers to `andThen`/`pure`, `defer`
-- to `deferThen`/`deferPure` (#824).  Nothing else about the lowering differs.
rewriteDo : Expr -> Expr
rewriteDo (EDo deferred stmts) = wrapDoOrigin stmts (lowerDo deferred stmts)
rewriteDo e = e

-- The prelude methods the lowerings here call for a notation, by a token that writes it.
-- Those calls carry the span of an expression beside the token, so a tool asked about the
-- token can say what may belong to it and no more.
export
notationMethods : String -> List String
notationMethods "<-" = ["andThen", "deferThen"]
notationMethods "do" = ["andThen", "pure"]
notationMethods "defer" = ["deferThen", "deferPure"]
notationMethods "[" = ["index", "setIndex", "slice"]
notationMethods "]" = ["index", "setIndex", "slice"]
notationMethods ".." = ["slice"]
notationMethods "..=" = ["slice"]
notationMethods ":=" = ["setIndex"]
notationMethods "{" = ["fromEntries"]
notationMethods "}" = ["fromEntries"]
notationMethods token
  -- the pieces of an interpolated string; a whole literal ends at its own quote
  | endsWith "\\{" token || token == "\"" || token == "\"\"\"" =
    ["display", "append"]
  | otherwise = []

-- the bind and return-position method names for a do- vs defer-block
bindMethodName : Bool -> String
bindMethodName True = "deferThen"
bindMethodName False = "andThen"

pureMethodName : Bool -> String
pureMethodName True = "deferPure"
pureMethodName False = "pure"

-- Phase 150: wrap the lowered chain in a transparent EDoOrigin carrying the
-- do-block's loc (the first statement's position) so a monad-constraint failure
-- surfaces as a tailored "do requires a monad" error instead of a baffling deep
-- `Type mismatch`.  A single trailing `do { e }` lowers to bare `e` (no monad
-- obligation) — leave it unwrapped so non-do expressions aren't mis-blamed.
wrapDoOrigin : List DoStmt -> Expr -> Expr
wrapDoOrigin [DoExpr _] lowered = lowered
wrapDoOrigin stmts lowered = match firstDoStmtLoc stmts
  Some l => EDoOrigin l lowered
  None => lowered

firstDoStmtLoc : List DoStmt -> Option Loc
firstDoStmtLoc [] = None
firstDoStmtLoc (s :: rest) = match doStmtLoc s
  Some l => Some l
  None => firstDoStmtLoc rest

doStmtLoc : DoStmt -> Option Loc
doStmtLoc (DoExpr e) = exprLoc e
doStmtLoc (DoBind _ e) = exprLoc e
doStmtLoc (DoLet _ _ _ e _) = exprLoc e
doStmtLoc (DoAssign _ e) = exprLoc e

exprLoc : Expr -> Option Loc
exprLoc (ELoc l _) = Some l
exprLoc (EApp f _) = exprLoc f
exprLoc _ = None

-- Each node the lowering synthesizes is located at the statement it stands for,
-- so a check on it names that statement: a bind's call at the statement's
-- expression, a `let`'s rest of the block at the value the block goes on to
-- return.  The continuation lambda carries no span of its own: its parameter
-- belongs to the bind around it, and its body is located.
lowerDo : Bool -> List DoStmt -> Expr
lowerDo _ [DoExpr e] = e
lowerDo d [DoBind pat e] =
  callAndThen d e pat (EApp (preludeRef (pureMethodName d)) (ELit LUnit))
lowerDo d ((DoExpr e) :: rest) = callAndThen d e PWild (lowerDo d rest)
lowerDo d ((DoBind pat e) :: rest) = callAndThen d e pat (lowerDo d rest)
lowerDo d ((DoLet _ isFun pat e site) :: rest) =
  let lowered = ELet site isFun pat e (lowerDo d rest)
  match site
    -- The parser's own `let` (`x : ty <- e`'s check, site `noDeclLoc`) belongs
    -- to the bind before it, whose span already encloses it.
    Loc _ 1 0 1 0 => lowered
    _ => locatedAt (doResultLoc rest) lowered
-- A bare `x = e` binds nothing in any block.  It lowers to a plain block that
-- holds it, ahead of the rest of the chain, so resolve reports it as it does
-- outside a `do` (`ReassignImmutable`), rather than the chain ending in a trap.
lowerDo _ [s@(DoAssign _ _)] = EBlock [s]
lowerDo d ((s@(DoAssign _ _)) :: rest) = EBlock [s, DoExpr (lowerDo d rest)]
lowerDo _ _ = fallthrough

-- The span of the statement whose value [stmts] returns: the first one that is
-- not a `let`.
doResultLoc : List DoStmt -> Option Loc
doResultLoc ((DoLet _ _ _ _ _) :: rest) = doResultLoc rest
doResultLoc ((DoExpr e) :: _) = exprSpanLoc e
doResultLoc ((DoBind _ e) :: _) = exprSpanLoc e
doResultLoc _ = None

locatedAt : Option Loc -> Expr -> Expr
locatedAt (Some l) e = ELoc l e
locatedAt None e = e

-- The span of [e] including a node the parser leaves unwrapped (an application,
-- an operator, a field access): from the earliest start to the latest end of its
-- outermost located parts.  A desugared node need not list its parts in source
-- order, so the extremes are taken over all of them.
export
exprSpanLoc : Expr -> Option Loc
exprSpanLoc e = joinLocs (outerLocs e [])

-- One span from the earliest start to the latest end of [locs].
export
joinLocs : List Loc -> Option Loc
joinLocs [] = None
joinLocs (l :: ls) = Some (widenLocs l ls)

widenLocs : Loc -> List Loc -> Loc
widenLocs acc [] = acc
widenLocs acc (l :: ls) = widenLocs (widenLoc acc l) ls

widenLoc : Loc -> Loc -> Loc
widenLoc (Loc f sl sc el ec) (Loc _ sl2 sc2 el2 ec2) =
  let (bl, bc) =
    if sl2 < sl || sl2 == sl && sc2 < sc then (sl2, sc2) else (sl, sc)
  let (xl, xc) =
    if el2 > el || el2 == el && ec2 > ec then (el2, ec2) else (el, ec)
  Loc f bl bc xl xc

outerLocs : Expr -> List Loc -> List Loc
outerLocs (ELoc l _) acc = l :: acc
outerLocs (EDoOrigin l _) acc = l :: acc
-- The commonest unwrapped nodes are walked directly; the rest through
-- `mapChildExprs`, whose rebuilt node is discarded.
outerLocs (EApp f x) acc = outerLocs f (outerLocs x acc)
outerLocs (EBinOp _ a b _) acc = outerLocs a (outerLocs b acc)
outerLocs (EFieldAccess r _ _) acc = outerLocs r acc
outerLocs e acc =
  let found = Ref acc
  let _ =
    mapChildExprs
      (child =>
        found := outerLocs child found.value
        child)
      e
  found.value

-- #894 review finding 1: `x <- b` / a bare statement line in `do` synthesizes
-- an `andThen` call (below), and typecheck's `inferApp` needs to tell THIS
-- SYNTHESIZED callee apart from a user's own explicit `andThen b f` call
-- (even one textually nested inside a do-bind's own scrutinee, e.g.
-- `x <- andThen b f` — a real false-positive shape, reproduced against #894's
-- first fix) so it can pick the right no-impl message. Tag the synthesized
-- callee — never the user's — with an `EDoOrigin` wrapper: it is already a
-- transparent marker threaded through every existing pass (`mapChildExprs`, the alpha-renaming pass,
-- `appSpineName`, …), so `inferApp` can recognize it by AST SHAPE alone, off
-- the exact node it was called for — no ambient/dynamic state, so no risk of
-- leaking into an unrelated nested application the way a global flag would.
-- Falls back to a plain (untagged) `andThen` callee when the scrutinee carries
-- no `Loc` (rare — `exprLoc` bottoms out); `inferApp` then falls back to the
-- general container/List/Array message, which is safe, just less precise.
callAndThen : Bool -> Expr -> Pat -> Expr -> Expr
callAndThen d e pat body =
  let site = exprSpanLoc e
  let cont = doCont site pat body
  locatedAt site (match exprLoc e
    Some l => EApp (EApp (EDoOrigin l (preludeRef (bindMethodName d))) e) cont
    None => callPrelude (bindMethodName d) e cont)

-- A refutable bind matches inside a callback. Its miss belongs to the bound
-- expression even when the monad invokes the callback from a different site.
doCont : Option Loc -> Pat -> Expr -> Expr
doCont _ (pat@(PVar _ _ _)) body = ELam [pat] body
doCont _ (PWild | PLoc _ PWild) body = ELam [PWild] body
doCont site pat body =
  ELam [genPVar doX] (locatedAt site (EMatch (EVar doX) [Arm pat [] body]))

-- ── Pass: expand_decl (`deriving` → generated impls) ──────────────────────
-- The Eq/Debug/Display/Ord/Generic
-- derivers, PLUS `Hashable` (#422), which
-- generates the djb2 fold core.mdk's `Hashable` doc specifies.  A
-- `data`/`newtype` with derives becomes the decl (derives cleared)
-- followed by one generated impl per derived interface; a `newtype` derives via
-- a synthetic single-variant data deriver.  Generated bodies are core (no sugar),
-- so they pass through the later passes unchanged.  Generated names are
-- positional (`__a%d`/`__b%d`) — deterministic, matching the reference.
-- `checkDerives` below reports a name no deriver claims.
expandDecl : Decl -> List Decl
-- #1110: record UPDATE — `deriving` is consumed here, identity must survive it.
expandDecl (d@(DData { dataName = name, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataDerives = derives })) =
  DData { d | dataDerives = [] }
    :: (if isEmptyL (appliedParams params variants) then
      deriveImpls (deriveForData name params kinds variants) derives
    else
      [])
expandDecl (d@(DNewtype { newtypeName = name, newtypeParams = params, newtypeParamKinds = kinds, newtypeCtor = con, newtypeFieldTy = fty, newtypeDerives = derives })) =
  DNewtype { d | newtypeDerives = [] }
    :: (if isEmptyL (appliedParams params [Variant con (ConPos [fty])]) then
      deriveImpls (deriveForNewtype name params kinds con fty) derives
    else
      [])
expandDecl d = [d]

deriveImpls : (String -> Option Decl) -> List DeriveRef -> List Decl
deriveImpls _ [] = []
deriveImpls f ((DeriveRef name loc) :: ds) = match f name
  Some gen => derivedAt loc gen :: deriveImpls f ds
  None => deriveImpls f ds

-- Every `data` deriver, keyed by the name that selects it in `deriving (…)`.
-- This list is THE single source of truth: `deriveForData` looks a name up here,
-- and the "supported: …" copy in the unknown-derive diagnostic (#421) is
-- `map fst` of this same list — so a deriver added later (#422's `Hashable`)
-- both starts working AND starts being advertised by the message, with no
-- hand-typed list to rot.
-- The generator is a THUNK on purpose: Medaka is strict, so an eager
-- `List (String, Decl)` would run every deriver on every lookup.
export
dataDerivers : String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (String, Unit -> Decl)
dataDerivers name params kinds variants = [
  ("Eq", _ => applyDeriveParams name params kinds (deriveEqData name variants)),
  (
    "Ord",
    _ => applyDeriveParams name params kinds (deriveOrdData name variants),
  ),
  (
    "Debug",
    _ =>
      applyDeriveParams
        name
        params
        kinds
        (deriveShowData "Debug" "debug" name variants),
  ),
  (
    "Display",
    _ =>
      applyDeriveParams
        name
        params
        kinds
        (deriveShowData "Display" "display" name variants),
  ),
  (
    "Generic",
    _ => applyDeriveParams name params kinds (deriveGenericData name variants),
  ),
  (
    "Hashable",
    _ => applyDeriveParams name params kinds (deriveHashData name variants),
  ),
]

-- Force the deriver `iface` selects, or None when no deriver claims the name.
lookupDeriver : String -> List (String, Unit -> Decl) -> Option Decl
lookupDeriver _ [] = None
lookupDeriver n ((k, f) :: rest)
  | n == k = Some (f ())
  | otherwise = lookupDeriver n rest

deriveForData : String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  String ->
  Option Decl
deriveForData name params kinds variants iface =
  lookupDeriver iface (dataDerivers name params kinds variants)

-- Every `newtype` deriver: a newtype is a single-constructor, single-field data
-- type, so it derives what that data type derives. `Num` has no deriver on either
-- form (docs/guide/05-interfaces.md).
export
newtypeDerivers : String ->
  List String ->
  List (Option KindAnn) ->
  String ->
  Ty ->
  List (String, Unit -> Decl)
newtypeDerivers name params kinds con fty =
  dataDerivers name params kinds [Variant con (ConPos [fty])]

deriveForNewtype : String ->
  List String ->
  List (Option KindAnn) ->
  String ->
  Ty ->
  String ->
  Option Decl
deriveForNewtype name params kinds con fty iface =
  lookupDeriver iface (newtypeDerivers name params kinds con fty)

-- ── Pass: unknown `deriving (…)` names (standalone, pre-desugar) ─────────────
-- `expandDecl` DROPS any derive name it has no deriver for, so `deriving (Banana)`
-- generated nothing and said nothing (#421): the failure surfaced later and
-- elsewhere as "No impl of Banana for X" at the first use site — or never, when the
-- impl was only needed on a rare path.  This standalone pass reports each such
-- name.  It must run on the RAW pre-desugar AST because that is the only tree that
-- still HAS the derives (`expandDecl` clears the field), exactly like
-- `checkGuardExhaustiveness`'s standalone pass over the surface `EGuards` shape.
-- Pure: it returns messages + locs and the driver pushes them, so errors keep
-- accumulating rather than raising here.
export
checkDerives : List Decl -> List (String, Option Loc)
checkDerives decls = flatMap declDeriveErrors decls

-- The `match derives` guard is load-bearing, not style: Medaka is strict, so
-- passing `map fst (dataDerivers …)` to a decl with NO derives would still build
-- the deriver table for every `data` in the program.
declDeriveErrors : Decl -> List (String, Option Loc)
declDeriveErrors (DData { dataName = name, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataDerives = derives }) =
  match derives
    [] => []
    _ =>
      let supported = map fst (dataDerivers name params kinds variants)
      flatMap (unknownDerive name supported) derives
        ++ flatMap
          (appliedParamDerive name supported (appliedParams params variants))
          derives
declDeriveErrors (DNewtype { newtypeName = name, newtypeParams = params, newtypeParamKinds = kinds, newtypeCtor = con, newtypeFieldTy = fty, newtypeDerives = derives }) =
  match derives
    [] => []
    _ =>
      let supported = map fst (newtypeDerivers name params kinds con fty)
      let applied = appliedParams params [Variant con (ConPos [fty])]
      flatMap (unknownDerive name supported) derives
        ++ flatMap (appliedParamDerive name supported applied) derives
declDeriveErrors (DAttrib _ d) = declDeriveErrors d
declDeriveErrors _ = []

unknownDerive : String -> List String -> DeriveRef -> List (String, Option Loc)
unknownDerive tyName supported (DeriveRef n loc)
  | contains n supported = []
  | otherwise = [(cannotDeriveMsg tyName supported n, loc)]

-- A deriver's impl asks its interface of each type parameter alone
-- (`requires Eq f`), which a parameter a field applies to arguments (`f Int`)
-- cannot answer, so no impl is generated for such a type (`expandDecl`) and
-- each derive that has a deriver is reported here, at its own name.
appliedParamDerive : String ->
  List String ->
  List String ->
  DeriveRef ->
  List (String, Option Loc)
appliedParamDerive tyName supported (p :: _) (DeriveRef n loc)
  | contains n supported = [(appliedParamMsg tyName n p, loc)]
appliedParamDerive _ _ _ _ = []

appliedParamMsg : String -> String -> String -> String
appliedParamMsg tyName n p =
  "cannot derive `\{n}` for `\{tyName}`: a field applies the parameter `\{p}` to arguments, and a derived impl asks `\{n}` of each parameter alone; write `impl \{n} (\{tyName} …)` by hand, with a `requires` on that field's type"

-- The parameters among [params] that a field of [variants] applies to arguments.
appliedParams : List String -> List Variant -> List String
appliedParams params variants =
  flatMap (appliedIn params) (flatMap variantFieldTys variants)

appliedIn : List String -> Ty -> List String
appliedIn params (TyApp (TyVar p) x) =
  (if contains p params then [p] else []) ++ appliedIn params x
appliedIn params (TyApp f x) = appliedIn params f ++ appliedIn params x
appliedIn params (TyFun a b) = appliedIn params a ++ appliedIn params b
appliedIn params (TyTuple ts) = flatMap (appliedIn params) ts
appliedIn params (TyEffect _ _ t) = appliedIn params t
appliedIn params (TyConstrained _ t) = appliedIn params t
appliedIn params (TyNamed _ t _) = appliedIn params t
appliedIn params (TyQual t _ _) = appliedIn params t
appliedIn _ (TyVar _ | TyCon {} | TyRow _ _ _ | TyAuth _ _) = []

-- Reports what was OBSERVED (no deriver claims this name), not a conclusion
-- ("unknown interface") — `Num` IS a real interface, it just has no deriver here.
cannotDeriveMsg : String -> List String -> String -> String
cannotDeriveMsg tyName supported n =
  "cannot derive `\{n}` for `\{tyName}`; supported: \{joinWith ", " supported}"

-- rewrite a generated impl's head/constraints for the type's params:
-- `data Box a deriving Eq` → `impl Eq (Box a) requires Eq a`
-- The head applies EVERY parameter (a row or authority parameter is a slot of
-- the type); a `requires` is owed only by the `Type`-kinded ones — an
-- effect row or an authority has no `Eq`.
applyDeriveParams : String ->
  List String ->
  List (Option KindAnn) ->
  Decl ->
  Decl
applyDeriveParams name params kinds (d@(DImpl { iface, ... })) = DImpl { d |
  tys = [appliedHead name params],
  reqs = paramRequires iface (typeKindedParams params kinds),
}
applyDeriveParams _ _ _ d = d

-- positional with the kinds; an unannotated parameter is `Type` (§6.3).
export
typeKindedParams : List String -> List (Option KindAnn) -> List String
typeKindedParams (_ :: ps) ((Some KindEffect) :: ks) = typeKindedParams ps ks
typeKindedParams (_ :: ps) ((Some (KindAuthority _ _ _ _)) :: ks) =
  typeKindedParams ps ks
typeKindedParams (p :: ps) (_ :: ks) = p :: typeKindedParams ps ks
typeKindedParams ps [] = ps
typeKindedParams [] _ = []

appliedHead : String -> List String -> Ty
appliedHead name params = appliedHeadGo (tyConUnresolved name None) params

appliedHeadGo : Ty -> List String -> Ty
appliedHeadGo acc [] = acc
appliedHeadGo acc (p :: ps) = appliedHeadGo (TyApp acc (TyVar p)) ps

paramRequires : String -> List String -> List Require
paramRequires iface params = map (paramReq iface) params

paramReq : String -> String -> Require
paramReq iface p = requireUnresolved iface [TyVar p] None

conArity : Variant -> Int
conArity (Variant _ (ConPos tys)) = listLen tys
conArity (Variant _ (ConNamed fs _)) = listLen fs

-- positional binder names: genVars derA 2 = ["$der$a0", "$der$a1"]
genVars : String -> Int -> List String
genVars prefix n = genVarsGo prefix 0 n

genVarsGo : String -> Int -> Int -> List String
genVarsGo prefix i0 n = go i0
  where
    go i
      | i >= n = []
      | otherwise = prefix ++ intToString i :: go (i + 1)

-- Bind a variant's fields to the positional binder vars the derived body uses.
-- A positional (ConPos) variant yields `PCon C [PVar v0, …]`. A named-field
-- (ConNamed / record-shaped) variant yields a record pattern
-- `PRec C { f0 = v0, … }`: eval builds a constructor that `ctorFieldOrdersRef`
-- does not hold (a driver that has not seeded the table) as a by-name VRecord,
-- which only `PRec` matches.  `PRec` also matches the positional VCon a held
-- constructor builds, and the emitter rewrites it to `PCon`, so the derived match
-- works on every value shape.
conBindPat : Variant -> List String -> Pat
conBindPat (Variant cname (ConPos _)) vars =
  PCon cname OriginUnresolved (map genPVar vars)
conBindPat (Variant cname (ConNamed fs _)) vars =
  PRec cname OriginUnresolved (recPatFields fs vars) False

recPatFields : List Field -> List String -> List RecPatField
recPatFields [] _ = []
recPatFields _ [] = []
recPatFields ((Field n _) :: fs) (v :: vs) =
  RecPatField n (Loc "" 0 0 0 0) noBinderId (Some (genPVar v))
    :: recPatFields fs vs

-- Debug and Display share the rendering ("Con " ++ <call> a0 ++ " " ++ …);
-- only the interface + method-call name differ.
deriveShowData : String -> String -> String -> List Variant -> Decl
deriveShowData iface callName name variants = derivedImpl iface name [
  ImplMethod
    callName
    [genPVar derX]
    (EMatch (EVar derX) (map (showArm callName) variants)),
]

showArm : String -> Variant -> Arm
showArm callName (v@(Variant cname payload)) =
  let vars = genVars derA (conArity v)
  Arm (conBindPat v vars) [] (showBody callName cname payload vars)

-- A positional variant renders `Con a0 a1 …`; a named-field (ConNamed /
-- record-shaped) variant renders `Con { f0 = a0, f1 = a1, … }`, matching the
-- surface record literal syntax.
showBody : String -> String -> ConPayload -> List String -> Expr
showBody _ cname _ [] = ELit (LString cname)
showBody callName cname (ConNamed fs _) (v :: vs) =
  concatStrings
    (ELit (LString (cname ++ " {"))
      :: showNamedParts callName 0 fs (v :: vs) ++ [ELit (LString " }")])
showBody callName cname _ (v :: vs) =
  concatStrings
    (ELit (LString (cname ++ " ")) :: showFieldParts callName 0 (v :: vs))

showFieldParts : String -> Int -> List String -> List Expr
showFieldParts _ _ [] = []
showFieldParts callName i (v :: vs) =
  showFieldPart callName i v ++ showFieldParts callName (i + 1) vs

-- Nested field args are wrapped through the prelude's `derivedDebugWrap` (for
-- `debug`) or `derivedDisplayWrap` (for `display`), both in `core.mdk`, so a
-- nested constructor application stays parenthesized —
-- `Branch (Branch (Leaf 1) (Leaf 2)) (Leaf 3)`, not
-- `Branch Branch Leaf 1 Leaf 2 Leaf 3`. See `core.mdk` for the rationale of
-- each; `Debug` skips string and char literals when it looks for a top-level
-- space, as the prelude's own `Debug` impls do, and `Display` does not.
showFieldPart : String -> Int -> String -> List Expr
showFieldPart callName 0 v = [wrappedFieldCall callName v]
showFieldPart callName _ v = [ELit (LString " "), wrappedFieldCall callName v]

wrappedFieldCall : String -> String -> Expr
wrappedFieldCall callName v =
  EApp
    (preludeRef (fieldWrapName callName))
    (EApp (preludeRef callName) (EVar v))

fieldWrapName : String -> String
fieldWrapName "debug" = "derivedDebugWrap"
fieldWrapName _ = "derivedDisplayWrap"

-- ` f0 = <call> a0, f1 = <call> a1, …` inside the record braces.
showNamedParts : String -> Int -> List Field -> List String -> List Expr
showNamedParts _ _ [] _ = []
showNamedParts _ _ _ [] = []
showNamedParts callName i ((Field fn _) :: fs) (v :: vs) =
  showNamedPart callName i fn v ++ showNamedParts callName (i + 1) fs vs

showNamedPart : String -> Int -> String -> String -> List Expr
showNamedPart callName 0 fn v =
  [ELit (LString " \{fn} = "), EApp (preludeRef callName) (EVar v)]
showNamedPart callName _ fn v =
  [ELit (LString ", \{fn} = "), EApp (preludeRef callName) (EVar v)]

-- Eq: same-constructor arms compare fields pairwise; a cross-constructor
-- wildcard arm (only with ≥2 variants) returns False.
deriveEqData : String -> List Variant -> Decl
deriveEqData name variants = derivedImpl "Eq" name [
  binMethod
    "eq"
    derX
    derY
    (EMatch (ETuple [EVar derX, EVar derY]) (eqArms variants)),
]

eqArms : List Variant -> List Arm
eqArms variants
  | listLen variants > 1 =
    map eqSameConArm variants ++ [Arm (PTuple [PWild, PWild]) [] (EVar "False")]
  | otherwise = map eqSameConArm variants

eqSameConArm : Variant -> Arm
eqSameConArm (v@(Variant _ _)) =
  let n = conArity v
  Arm
    (PTuple [
      conBindPat v (genVars derA n),
      conBindPat v (genVars derB n),
    ])
    []
    (eqBody n (genVars derA n) (genVars derB n))

eqBody : Int -> List String -> List String -> Expr
eqBody 0 _ _ = EVar "True"
eqBody _ avars bvars = andAll (zipEqCalls avars bvars)

zipEqCalls : List String -> List String -> List Expr
zipEqCalls [] _ = []
zipEqCalls _ [] = []
zipEqCalls (a :: arest) (b :: brest) =
  callPrelude "eq" (EVar a) (EVar b) :: zipEqCalls arest brest

andAll : List Expr -> Expr
andAll [] = EVar "True"
andAll (first :: rest) = andLeft first rest

andLeft : Expr -> List Expr -> Expr
andLeft acc [] = acc
andLeft acc (e :: rest) = andLeft (binOp "&&" acc e) rest

-- Ord: values of one constructor compare their fields lexicographically, and
-- values of different constructors compare by declaration order.  A type of few
-- constructors has an arm for each pair of them; the arms of a larger one would
-- grow as the square of its constructors, so it has one for each constructor with
-- fields and a last one that compares the constructors' places.
deriveOrdData : String -> List Variant -> Decl
deriveOrdData name variants = derivedImpl "Ord" name [
  binMethod
    "compare"
    derX
    derY
    (EMatch (ETuple [EVar derX, EVar derY]) (ordArms variants)),
]

ordArms : List Variant -> List Arm
ordArms variants =
  let indexed = indexFrom 0 variants
  if listLen variants <= ordPairLimit then
    flatMap (ordRow indexed) indexed
  else
    let withFields = filter ((_, v) => conArity v > 0) indexed
    map ((i, v) => ordCell i v (i, v)) withFields
      ++ [Arm PWild [] (ordByPlace indexed)]

-- The most constructors a type has whose derived `Ord` compares them pair by
-- pair.  That form runs faster at every size, and up to this one its arms cost
-- little to check.
ordPairLimit : Int
ordPairLimit = 20

ordByPlace : List (Int, Variant) -> Expr
ordByPlace indexed =
  let place = subject => EMatch (EVar subject) (map placeArm indexed)
  callPrelude
    "compare"
    (EAnnot (place derX) (tyConBuiltin "Int" None))
    (place derY)

placeArm : (Int, Variant) -> Arm
placeArm (i, v) = Arm (conBindPat v (genVars derA (conArity v))) [] (intLit i)

indexFrom : Int -> List a -> List (Int, a)
indexFrom _ [] = []
indexFrom i (x :: xs) = (i, x) :: indexFrom (i + 1) xs

ordRow : List (Int, Variant) -> (Int, Variant) -> List Arm
ordRow indexed (i, vi) = map (ordCell i vi) indexed

ordCell : Int -> Variant -> (Int, Variant) -> Arm
ordCell i vi (j, vj) =
  let avars = genVars derA (conArity vi)
  let bvars = genVars derB (conArity vj)
  Arm
    (PTuple [conBindPat vi avars, conBindPat vj bvars])
    []
    (ordBody i j avars bvars)

ordBody : Int -> Int -> List String -> List String -> Expr
ordBody i j avars bvars
  | i < j = EVar "Lt"
  | i > j = EVar "Gt"
  | otherwise = lexCompareExprs (zipExprPairs avars bvars)

zipExprPairs : List String -> List String -> List (Expr, Expr)
zipExprPairs [] _ = []
zipExprPairs _ [] = []
zipExprPairs (a :: arest) (b :: brest) =
  (EVar a, EVar b) :: zipExprPairs arest brest

-- Lexicographic chain: `compare a b` per pair, short-circuiting on the first
-- non-Eq result.
lexCompareExprs : List (Expr, Expr) -> Expr
lexCompareExprs [] = EVar "Eq"
lexCompareExprs [(ea, eb)] = callPrelude "compare" ea eb
lexCompareExprs ((ea, eb) :: rest) = EMatch (callPrelude "compare" ea eb) [
  Arm (PCon "Eq" OriginUnresolved []) [] (lexCompareExprs rest),
  Arm (genPVar derC) [] (EVar derC),
]

-- Hashable: the djb2-style fold core.mdk's `Hashable` doc specifies — seed the
-- accumulator with the constructor's ordinal, then `acc = acc * 33 + hash field`
-- left-to-right.  One arm per constructor, so the ordinal seed is what keeps
-- `A 1` and `B 1` apart.  Each step is the prelude's private `derivedHashStep`,
-- the step the hand-written compound impls use (`hash (a, b) = derivedHashStep
-- (hash a) (hash b)`), which is why a derived and a hand-written impl of the same
-- shape agree.  The step computes in `U64`, so it wraps where an `Int` fold
-- would overflow.
--
-- Deliberately does NOT mask the result non-negative: the fold goes negative
-- routinely, and the `Hashable` contract requires only that equal values hash
-- equal, never non-negativity; both consumers mask at the point of use
-- (`slotOf` in hash_map/hash_set, #416).
deriveHashData : String -> List Variant -> Decl
deriveHashData name variants = derivedImpl "Hashable" name [
  ImplMethod
    "hash"
    [genPVar derX]
    (EMatch (EVar derX) (map hashArm (indexFrom 0 variants))),
]

hashArm : (Int, Variant) -> Arm
hashArm (i, v) =
  let vars = genVars derA (conArity v)
  Arm (conBindPat v vars) [] (hashFold (intLit i) vars)

-- `derivedHashStep acc (hash field)` per field, left-to-right.  A field-less
-- constructor hashes to its bare ordinal (matching core.mdk's `hash None = 1`).
hashFold : Expr -> List String -> Expr
hashFold acc [] = acc
hashFold acc (v :: vs) =
  hashFold
    (EApp
      (EApp (preludeRef "derivedHashStep") acc)
      (EApp (preludeRef "hash") (EVar v)))
    vs

-- Generic: one arm per constructor → RCon name [toRep a0, …]
deriveGenericData : String -> List Variant -> Decl
deriveGenericData name variants = derivedImpl "Generic" name [
  ImplMethod
    "toRep"
    [genPVar derX]
    (EMatch (EVar derX) (map genericArm variants)),
]

genericArm : Variant -> Arm
genericArm (v@(Variant cname payload)) =
  let vars = genVars derA (conArity v)
  Arm (conBindPat v vars) [] (genericRep cname payload vars)

-- Positional variant → `RCon name [toRep a0, …]`; named-field (record-shaped)
-- variant → `RRecord name [RField { fieldName = "f", fieldRep = toRep a0 }, …]`,
-- so `toRep` reflects the field labels a record carries.
genericRep : String -> ConPayload -> List String -> Expr
genericRep cname (ConNamed fs _) vars =
  callBin "RRecord" (ELit (LString cname)) (EListLit (genericRFields fs vars))
genericRep cname _ vars =
  callBin "RCon" (ELit (LString cname)) (EListLit (map repOf vars))

genericRFields : List Field -> List String -> List Expr
genericRFields [] _ = []
genericRFields _ [] = []
genericRFields ((Field fn _) :: fs) (v :: vs) =
  ERecordCreate "RField" OriginUnresolved [
      FieldAssign "fieldName" (ELit (LString fn)),
      FieldAssign "fieldRep" (repOf v),
    ]
    :: genericRFields fs vs

repOf : String -> Expr
repOf x = EApp (preludeRef "toRep") (EVar x)

-- ── Pass: merge_iface_defaults (coalesce split interface-method entries) ──
-- The parser splits an interface method with both a signature line (`f : T`,
-- default None) and a default-clause line (`f p = body`, type TyVar "_", Some)
-- into two entries; merge them by name into one (first-seen position, the real
-- type, the present default).  Default clauses that another member's default
-- interrupts stay apart, as `coalesceClauses` leaves a local group's, and so does
-- a second signature of one member, so the
-- interface then holds two entries of one name, which resolve refuses.
mergeIfaceDefaults : List Decl -> List Decl
mergeIfaceDefaults prog = map mergeIfaceDecl prog

mergeIfaceDecl : Decl -> Decl
mergeIfaceDecl (d@(DInterface { methods, ... })) =
  DInterface { d | methods = mergeIfaceMethods methods }
mergeIfaceDecl (d@(DAttrib _ _ | DTypeSig _ _ _ _ | DExtern _ | DFunDef _ _ _ _ _ _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DImpl {} | DTypeAlias {} | DNewtype {} | DLetGroup _ _)) =
  d

-- `OrdMap` iterates key-sorted, not insertion order, so "first-seen position"
-- is preserved separately via `order` (a reversed name list, one cons per
-- first-seen method, no per-step copy) and reconstructed at the end by
-- looking each name back up in the map — never by iterating the map itself.
mergeIfaceMethods : List IfaceMethod -> List IfaceMethod
mergeIfaceMethods methods =
  let merged =
    fold
      insertMethod
      MergedMethods {
        byName = omEmpty,
        order = [],
        lastDefault = "",
        apart = [],
      }
      methods
  map (methodAt merged.byName) (reverseL merged.order) ++ reverseL merged.apart

-- `lastDefault` is the member whose default clause was read last, and `apart`
-- the clauses that reopen a default after another member's, newest first.
data MergedMethods = MergedMethods {
  byName : OrdMap IfaceMethod,
  order : List String,
  lastDefault : String,
  apart : List IfaceMethod,
}

methodAt : OrdMap IfaceMethod -> String -> IfaceMethod
methodAt byName n =
  optionOrPanic
    "mergeIfaceMethods: unreachable — name inserted but missing"
    (omLookup n byName)

insertMethod : MergedMethods -> IfaceMethod -> MergedMethods
insertMethod acc m =
  let name = methodName m
  let last = if hasDefault m then name else acc.lastDefault
  match omLookup name acc.byName
    None => { acc |
      byName = omInsert name m acc.byName,
      order = name :: acc.order,
      lastDefault = last,
    }
    Some prev if hasSignature prev && hasSignature m =>
      { acc | apart = m :: acc.apart, lastDefault = last }
    Some prev if hasDefault prev
      && hasDefault m
      && acc.lastDefault /= name =>
      { acc | apart = m :: acc.apart, lastDefault = last }
    Some prev => { acc |
      byName = omInsert name (mergeTwo prev m) acc.byName,
      lastDefault = last,
    }

hasDefault : IfaceMethod -> Bool
hasDefault (IfaceMethod _ _ def _) = isSome def

hasSignature : IfaceMethod -> Bool
hasSignature (IfaceMethod _ (TyVar "_") _ _) = False
hasSignature _ = True

mergeTwo : IfaceMethod -> IfaceMethod -> IfaceMethod
mergeTwo (IfaceMethod n prevTy prevDef prevLoc) (IfaceMethod _ mTy mDef mLoc) =
  IfaceMethod
    n
    (mergedType prevTy mTy)
    (mergedDefault prevDef mDef)
    (mergedLoc prevLoc mLoc)

mergedType : Ty -> Ty -> Ty
mergedType (TyVar "_") mTy = mTy
mergedType prevTy _ = prevTy

mergedDefault : Option MethodDefault ->
  Option MethodDefault ->
  Option MethodDefault
mergedDefault (Some (MethodDefault prev)) (Some (MethodDefault more)) =
  Some (MethodDefault (prev ++ more))
mergedDefault (Some d) None = Some d
mergedDefault None mDef = mDef

-- #1499 / D2: the method-NAME span, merged under the same "first concrete value
-- wins" policy `mergedDefault` above uses -- the earlier partial declaration of
-- the method keeps its own name token as the diagnostic anchor.
mergedLoc : Option Loc -> Option Loc -> Option Loc
mergedLoc (Some l) _ = Some l
mergedLoc None mLoc = mLoc

methodName : IfaceMethod -> String
methodName (IfaceMethod n _ _ _) = n

concatMapDecl : (Decl -> List Decl) -> List Decl -> List Decl
concatMapDecl f prog = concatLists (map f prog)

concatLists : List (List a) -> List a
concatLists [] = []
concatLists (xs :: rest) = xs ++ concatLists rest

-- ── Pass: desugar_record_puns ────────────────────────────────────────────
-- `Name { a, b }` (all bare vars, no `=`) parses as ESetLit; when Name is a
-- record type this is pun sugar for `Name { a = a, b = b }` → ERecordCreate.
-- Runs before container-literal lowering so genuine Map/Set literals remain.
-- Names that can head a record-literal brace = every ConNamed constructor of a
-- `data` decl (records are the `data X = { … }` short form, whose synthesized
-- ctor is the type name; explicit named-payload ctors `data T = MkT { … }`
-- qualify too).
export
collectRecordNames : List Decl -> List String
collectRecordNames [] = []
collectRecordNames ((DData { dataCtors = variants }) :: rest) =
  conNamedCtorNames variants ++ collectRecordNames rest
collectRecordNames (_ :: rest) = collectRecordNames rest

conNamedCtorNames : List Variant -> List String
conNamedCtorNames [] = []
conNamedCtorNames ((Variant n (ConNamed _ _)) :: rest) =
  n :: conNamedCtorNames rest
conNamedCtorNames ((Variant _ (ConPos _)) :: rest) = conNamedCtorNames rest

rewriteRecordPun : List String -> Expr -> Expr
rewriteRecordPun recordNames (ESetLit name items)
  | contains name recordNames && listLen items > 0 && allList isVarExpr items =
    ERecordCreate name OriginUnresolved (map punField items)
rewriteRecordPun _ e = e

isVarExpr : Expr -> Bool
isVarExpr (ELoc _ e) = isVarExpr e
isVarExpr (EDoOrigin _ e) = isVarExpr e
isVarExpr (EVar _) = True
isVarExpr _ = False

-- The value keeps the element's span: it is the expression the field holds.
punField : Expr -> FieldAssign
punField e = match punName e
  Some n => FieldAssign n e
  None => FieldAssign "" (EVar "")

punName : Expr -> Option String
punName (ELoc _ e) = punName e
punName (EDoOrigin _ e) = punName e
punName (EVar n) = Some n
punName _ = None

-- `Name { a, b }` of a record another module declares: this pass sees only the
-- module's own records, so it lowers that brace as a set literal of the bare
-- names.  Resolve knows the record constructors a module imports and hands them
-- here as [records]; each such lowered literal becomes the pun it was written as.
export
punImportedRecords : List String -> List Decl -> List Decl
punImportedRecords [] prog = prog
punImportedRecords records prog = map (mapDeclBodies go) prog
  where
    go e = match punOfLoweredSet records e
      Some pun => pun
      None => mapChildExprs go e

punOfLoweredSet : List String -> Expr -> Option Expr
punOfLoweredSet records (EHeadAnnot (EApp (EVar f) (EListLit items)) (TyApp (TyCon { tyConName = name }) (TyVar "_a")))
  | f == preludeQualified "fromEntries"
    && contains name records
    && listLen items > 0
    && allList isVarExpr items =
    Some (ERecordCreate name OriginUnresolved (map punField items))
punOfLoweredSet _ _ = None

-- ── Pass: lower_container_literals ────────────────────────────────────────
--   Map { k1 => v1, … }  ⇒  (fromEntries [(k1, v1), …] :~ Name _k _v)
--   Set { e1, … }        ⇒  (fromEntries [e1, …]       :~ Name _a)
-- The `:~` head-pin (EHeadAnnot) fixes the result type so `fromEntries`
-- dispatches by the literal's named type.  (Runs after record puns.)
-- Classify a record pun before descending: a single-expression do block can
-- lower to a variable, but was not a written field pun. Do lowering sees
-- the lowered child literals when it computes statement spans.
lowerLiteralsAndDo : List String -> Expr -> Expr
lowerLiteralsAndDo records = go
  where
    go e =
      rewriteDo
        (lowerContainerLiterals (mapChildExprs go (rewriteRecordPun records e)))

lowerContainerLiterals : Expr -> Expr
lowerContainerLiterals (EMapLit name kvs) =
  EHeadAnnot
    (EApp (preludeRef "fromEntries") (EListLit (map kvToTuple kvs)))
    (pinType name [TyVar "_k", TyVar "_v"])
lowerContainerLiterals (ESetLit name items) =
  EHeadAnnot
    (EApp (preludeRef "fromEntries") (EListLit items))
    (pinType name [TyVar "_a"])
lowerContainerLiterals e = e

-- The pair an entry stands for, located as the entry is written, from its key
-- to its value: a check on the pair names the entry.
kvToTuple : (Expr, Expr) -> Expr
kvToTuple (k, v) =
  let pair = ETuple [k, v]
  locatedAt (exprSpanLoc pair) pair

pinType : String -> List Ty -> Ty
pinType name args = pinTypeGo (tyConUnresolved name None) args

pinTypeGo : Ty -> List Ty -> Ty
pinTypeGo acc [] = acc
pinTypeGo acc (t :: ts) = pinTypeGo (TyApp acc t) ts

-- ── Import aliasing: a qualified reference `A.name` → the flat name `A.name` ──
-- `import m as A` makes every value m exports available as `A.name`.  The grammar has
-- no notion of a qualified name — `A.name` parses as an ordinary FIELD ACCESS on a
-- variable `A` — so lower it here, before resolve, to a plain `EVar "A.name"`.
-- Resolve/typecheck/eval then bind it exactly like any other imported name (the import
-- machinery enters m's exports under precisely these dotted local names), and
-- `types/private_mangle.mdk` maps it back to m's real symbol.  A dot cannot occur in
-- a surface identifier, so the flat name is collision-free by construction.
--
-- The rewrite is scoped to the aliases THIS file declares, and the parser forces a
-- module alias to be Uppercase — so an ordinary `rec.field` access on a lowercase
-- local can never be captured here.
--
-- Exported: a doctest example is parsed and desugared standalone (its own tiny
-- `example = <expr>` program, with no `import … as A` decl of its own), so the
-- doctest driver (`tools/doctest.mdk`) computes the TARGET module's aliases once
-- and threads them in via `qualifyAliasRefsWith`, rather than this function ever
-- seeing them.
export
moduleAliases : List Decl -> List String
moduleAliases [] = []
moduleAliases ((DUse _ (UseAlias _ a) _) :: rest) = a :: moduleAliases rest
moduleAliases ((DAttrib _ d) :: rest) = moduleAliases [d] ++ moduleAliases rest
moduleAliases (_ :: rest) = moduleAliases rest

-- Same rewrite as `qualifyAliasRefs`, against an externally supplied alias list
-- rather than one derived from `prog` — for a program (a doctest synth decl)
-- that doesn't carry its own `import … as A` decls.
export
qualifyAliasRefsWith : List String -> List Decl -> List Decl
qualifyAliasRefsWith [] prog = prog
qualifyAliasRefsWith aliases prog = mapProg (rewriteAliasQual aliases) prog

-- No alias in this file ⇒ the identity, so an alias-free program is untouched.
-- A derived qualifier the file writes is an alias by the time this reads the
-- imports (`bindUsedQualifiers`).
qualifyAliasRefs : List Decl -> List Decl
qualifyAliasRefs prog =
  let bound = bindUsedQualifiers prog
  qualifyAliasRefsWith (moduleAliases bound) bound

-- The head must be matched THROUGH `ELoc` — the parser wraps every atom in the
-- transparent location wrapper, so the alias reference is `EFieldAccess (ELoc _ (EVar
-- "A")) "f"`, never a bare `EVar`.
rewriteAliasQual : List String -> Expr -> Expr
rewriteAliasQual aliases (e@(EFieldAccess head f _)) = match stripLocE head
  EVar a =>
    if contains a aliases then
      qualifiedAt head f (EVar (qualifiedLocal a f))
    else
      e
  _ => e
rewriteAliasQual _ e = e

-- The qualified name is located from its alias head through the member
-- (`V.toList`): the head's span is the only one the parser gave the
-- reference, so without it a diagnostic about the occurrence would point at
-- whatever was inferred last.
qualifiedAt : Expr -> String -> Expr -> Expr
qualifiedAt (ELoc (Loc file sl sc el ec) _) member e =
  ELoc (Loc file sl sc el (ec + 1 + stringLength member)) e
qualifiedAt _ _ e = e

-- ── The pass pipeline ─────────────────────────────────────────────────────
-- Pass order: unwrapAttributes → qualifyAliasRefs → mergeIfaceDefaults → expandDecl →
-- record puns → container literals → do blocks → indexed assignment →
-- rewriteSugar → scopePreludeRefs → stampBinderIds → renameSentinelExtern. The
-- stamp step mints every binder's id, with `""` as the module half; `desugarIn`
-- is the same pipeline for a caller that knows the module.
export
desugar : List Decl -> List Decl
desugar prog = desugarStamped "" "" prog

-- The prelude's text, or the extern catalog's, which holds no reference to scope.
export
desugarPrelude : List Decl -> List Decl
desugarPrelude prog = desugarStamped preludeModuleId "" prog

export
desugarIn : String -> List Decl -> List Decl
desugarIn mid prog = desugarStamped mid mid prog

-- The module [mid], its binders stamped under [stamp].  Only the id tells the
-- prelude from another module: a program may declare any of the prelude's names.
export
desugarStamped : String -> String -> List Decl -> List Decl
desugarStamped mid stamp prog =
  stageBump "desugar"
  let expanded =
    map unwrapAttributes prog
      |> qualifyAliasRefs
      |> mergeIfaceDefaults
      |> concatMapDecl expandDecl
  let literals = lowerLiteralsAndDo (collectRecordNames expanded)
  map (mapDeclBodies literals) expanded
    |> map (mapDeclBodies lowerSugar)
    |> scopePreludeRefs (mid == preludeModuleId)
    |> stampBinderIds stamp
    |> map renameSentinelExtern

-- ── Pass: unwrap attributes ───────────────────────────────────────────────
-- Runs first, so every later pass reads an attributed declaration as the bare
-- one.  `@noinline` over a function's signature or definition is the one
-- attribute a later stage acts on (`noInlineFnNames`, `ir/core_ir_lower.mdk`),
-- so it is the one wrapper kept, as a single layer.
unwrapAttributes : Decl -> Decl
unwrapAttributes (d@(DAttrib _ _)) =
  let bare = bareDecl d
  if any isNoInline (declAttrs d) && isFunctionDecl bare then
    DAttrib [AttrNoInline] bare
  else
    bare
unwrapAttributes d = d

isNoInline : Attr -> Bool
isNoInline AttrNoInline = True
isNoInline _ = False

isFunctionDecl : Decl -> Bool
isFunctionDecl (DTypeSig _ _ _ _) = True
isFunctionDecl (DFunDef _ _ _ _ _ _) = True
isFunctionDecl _ = False

-- The runtime extern declaration of a generated sentinel takes the sentinel's
-- unspellable name, so the declaration and the generated reference agree.
renameSentinelExtern : Decl -> Decl
renameSentinelExtern (DExtern d) =
  DExtern ({ d | edName = sentinelExternName d.edName })
renameSentinelExtern d = d

-- ── Pass: scope the generated prelude references ──────────────────────────
-- A program that uses a `preludeRef` gets the `import core as $core` that binds
-- it, placed first.  The prelude cannot import itself; there each reference
-- names its own top-level declaration, so it is spelled bare.
scopePreludeRefs : Bool -> List Decl -> List Decl
scopePreludeRefs True prog = mapProg barePreludeRef prog
scopePreludeRefs False prog =
  if any declHasPreludeRef prog then preludeAliasDecl :: prog else prog

preludeAliasDecl : Decl
preludeAliasDecl =
  DUse False (UseAlias ["core"] preludeAlias) (Loc "<desugar:core>" 1 1 1 1)

barePreludeRef : Expr -> Expr
barePreludeRef (e@(EVar n)) = match stripPrefix preludePrefix n
  Some bare => EVar bare
  None => e
barePreludeRef e = e

declHasPreludeRef : Decl -> Bool
declHasPreludeRef d = any ((DeclBody _ e) => hasPreludeRef e) (declBodies d)

hasPreludeRef : Expr -> Bool
hasPreludeRef (EVar n) = startsWith preludePrefix n
hasPreludeRef e = any hasPreludeRef (childExprs e)

preludePrefix : String
preludePrefix = preludeQualified ""

-- ── Pass: binder ids ──────────────────────────────────────────────────────
-- Every binder node gets a fresh `BinderId` (`frontend/ast.mdk`), whatever id it
-- carried before.  It runs LAST because the passes above copy subtrees: a guard
-- chain's fall-through expression lands in two arms, so a binder minted any
-- earlier would reach the typechecker twice under one id.  This walk rebuilds
-- each copy separately and gives each its own.
--
-- The ordinal comes from one process-global counter that nothing resets, so a
-- tree minted once and reused by later elaborations (the desugared-prelude
-- cache) can never collide with a tree minted after it.
binderOrdinalRef : Ref Int
binderOrdinalRef = Ref 0

export
freshBinderId : String -> BinderId
freshBinderId mid =
  let n = !binderOrdinalRef
  binderOrdinalRef := n + 1
  BinderId mid n

-- The first of [n] ordinals taken past the counter as one run, for a tree whose
-- binders were minted elsewhere and are moved onto the run.
export
reserveBinderOrdinals : Int -> Int
reserveBinderOrdinals n =
  let first = !binderOrdinalRef
  binderOrdinalRef := first + n
  first

stampBinderIds : String -> List Decl -> List Decl
stampBinderIds mid prog = map (stampDecl mid) prog

stampDecl : String -> Decl -> Decl
stampDecl mid (DFunDef pub n ps e site _) =
  DFunDef
    pub
    n
    (map (stampPat mid) ps)
    (stampExpr mid e)
    site
    (freshBinderId mid)
stampDecl mid (DLetGroup pub binds) =
  DLetGroup pub (map (stampLetBind mid) binds)
stampDecl mid (d@(DInterface { methods, ... })) =
  DInterface { d | methods = map (stampIfaceMethod mid) methods }
stampDecl mid (d@(DImpl { methods, ... })) =
  DImpl { d | methods = map (stampImplMethod mid) methods }
stampDecl mid (DProp pub name params loc body) =
  DProp pub name (map (stampPropParam mid) params) loc (stampExpr mid body)
stampDecl mid (DTest pub name loc body) =
  DTest pub name loc (stampExpr mid body)
stampDecl mid (DAttrib attrs d) = DAttrib attrs (stampDecl mid d)
stampDecl _ (d@(DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DTypeAlias {} | DNewtype {})) =
  d

-- A property parameter is a binder: one fresh id per parameter, in order.
stampPropParam : String -> PropParam -> PropParam
stampPropParam mid (PropParam x l _ ty) = PropParam x l (freshBinderId mid) ty

stampIfaceMethod : String -> IfaceMethod -> IfaceMethod
stampIfaceMethod _ (IfaceMethod n ty None mloc) = IfaceMethod n ty None mloc
stampIfaceMethod mid (IfaceMethod n ty (Some (MethodDefault cs)) mloc) =
  IfaceMethod n ty (Some (MethodDefault (map (stampFunClause mid) cs))) mloc

stampImplMethod : String -> ImplMethod -> ImplMethod
stampImplMethod mid (ImplMethod n ps e) =
  ImplMethod n (map (stampPat mid) ps) (stampExpr mid e)

stampExpr : String -> Expr -> Expr
stampExpr mid e = mapExpr (stampNode mid) e

-- One node's own binder positions; `mapExpr` reaches every node, so each binder
-- is minted exactly once.
stampNode : String -> Expr -> Expr
stampNode mid (ELam ps b) = ELam (map (stampPat mid) ps) b
stampNode mid (ELet m r p e1 e2) = ELet m r (stampPat mid p) e1 e2
stampNode mid (ELetGroup bs e2) = ELetGroup (map (stampLetBindHead mid) bs) e2
stampNode mid (EMatch e0 arms) = EMatch e0 (map (stampArm mid) arms)
stampNode mid (EGuards arms) = EGuards (map (stampGuardArm mid) arms)
stampNode mid (EBlock stmts) = EBlock (map (stampStmt mid) stmts)
stampNode mid (EDo d stmts) = EDo d (map (stampStmt mid) stmts)
stampNode _ e = e

-- A top-level group's clause bodies are walked here; an `ELetGroup`'s are
-- already `mapExpr` children of the group, so `stampNode` mints only the heads.
stampLetBind : String -> LetBind -> LetBind
stampLetBind mid (LetBind n clauses site _) =
  LetBind n (map (stampFunClause mid) clauses) site (freshBinderId mid)

stampFunClause : String -> FunClause -> FunClause
stampFunClause mid (FunClause ps b) =
  FunClause (map (stampPat mid) ps) (stampExpr mid b)

stampLetBindHead : String -> LetBind -> LetBind
stampLetBindHead mid (LetBind n clauses site _) =
  LetBind
    n
    (map
      (c => match c
        FunClause ps b => FunClause (map (stampPat mid) ps) b)
      clauses)
    site
    (freshBinderId mid)

stampArm : String -> Arm -> Arm
stampArm mid (Arm p gs b) = Arm (stampPat mid p) (map (stampGuard mid) gs) b

stampGuardArm : String -> GuardArm -> GuardArm
stampGuardArm mid (GuardArm gs b) = GuardArm (map (stampGuard mid) gs) b

stampGuard : String -> Guard -> Guard
stampGuard mid (GBind p e) = GBind (stampPat mid p) e
stampGuard _ g = g

stampStmt : String -> DoStmt -> DoStmt
stampStmt mid (DoBind p e) = DoBind (stampPat mid p) e
stampStmt mid (DoLet m r p e site) = DoLet m r (stampPat mid p) e site
stampStmt _ s = s

stampPat : String -> Pat -> Pat
stampPat mid p = stampPatBy (_ => freshBinderId mid) p

-- Stamp binders with ids drawn from `mint` (called with the binder's name).  An
-- or-pattern's alternatives bind the same names, so alternative 1 mints and the
-- rest reuse its ids: one binder per name, several definition sites.
stampPatBy : (String -> BinderId) -> Pat -> Pat
stampPatBy mint (PVar x l _) = PVar x l (mint x)
stampPatBy mint (PAs x l _ p) = PAs x l (mint x) (stampPatBy mint p)
stampPatBy mint (PCon c org ps) = PCon c org (map (stampPatBy mint) ps)
stampPatBy mint (PCons h t) = PCons (stampPatBy mint h) (stampPatBy mint t)
stampPatBy mint (PTuple ps) = PTuple (map (stampPatBy mint) ps)
stampPatBy mint (PList ps) = PList (map (stampPatBy mint) ps)
stampPatBy mint (PRec n org fields isOpen) =
  PRec n org (map (stampRecFieldBy mint) fields) isOpen
stampPatBy mint (POr (p :: ps)) =
  let first = stampPatBy mint p
  let shared = patBinderIds first
  POr (first :: map (stampPatBy (x => sharedBinderId mint shared x)) ps)
stampPatBy mint (PLoc l p) = PLoc l (stampPatBy mint p)
stampPatBy mint (PAnn p t) = PAnn (stampPatBy mint p) t
stampPatBy _ (p@(PWild | PLit _ | PRng _ _ _ | POr [])) = p

sharedBinderId : (String -> BinderId) ->
  List (String, BinderId) ->
  String ->
  BinderId
sharedBinderId mint shared x = match lookupAssoc x shared
  Some b => b
  None => mint x

-- The (name, id) pairs a stamped pattern binds; an or-pattern reads its first
-- alternative.
patBinderIds : Pat -> List (String, BinderId)
patBinderIds (PVar x _ b) = [(x, b)]
patBinderIds (PAs x _ b p) = (x, b) :: patBinderIds p
patBinderIds (PCon _ _ ps) = flatMap patBinderIds ps
patBinderIds (PCons h t) = patBinderIds h ++ patBinderIds t
patBinderIds (PTuple ps) = flatMap patBinderIds ps
patBinderIds (PList ps) = flatMap patBinderIds ps
patBinderIds (PRec _ _ fields _) = flatMap recFieldBinderIds fields
patBinderIds (POr (p :: _)) = patBinderIds p
patBinderIds (PAnn p _ | PLoc _ p) = patBinderIds p
patBinderIds (PWild | PLit _ | PRng _ _ _ | POr []) = []

recFieldBinderIds : RecPatField -> List (String, BinderId)
recFieldBinderIds (RecPatField l _ b None) = [(l, b)]
recFieldBinderIds (RecPatField _ _ _ (Some p)) = patBinderIds p

stampRecFieldBy : (String -> BinderId) -> RecPatField -> RecPatField
stampRecFieldBy mint (RecPatField l loc _ None) =
  RecPatField l loc (mint l) None
stampRecFieldBy mint (RecPatField l loc _ (Some p)) =
  RecPatField l loc noBinderId (Some (stampPatBy mint p))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "bindUsedQualifiers" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "variantFieldTys" false) (mem "OpPlace" true) (mem "unwrittenOp" false) (mem "ImplSource" true) (mem "TyConOrigin" true) (mem "patHasAnnot" false) (mem "firstTyLoc" false) (mem "noDeclLoc" false) (mem "orElseLoc" false) (mem "bareDecl" false) (mem "declAttrs" false) (mem "stripLocE" false) (mem "stripLocP" false) (mem "placedPat" false) (mem "isPathThrough" false) (mem "noBinderId" false) (mem "unminted" false) (mem "BinderId" true) (mem "KindAnn" true) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "Loc" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "qualifiedLocal" false) (mem "preludeAlias" false) (mem "preludeQualified" false) (mem "guardMiss" false) (mem "tyConBuiltin" false) (mem "tyConUnresolved" false) (mem "dImplUnresolved" false) (mem "requireUnresolved" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Attr" true) (mem "Decl" true) (mem "DeriveRef" true) (mem "Route" true))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "joinWith" false) (mem "contains" false) (mem "allList" false) (mem "fallthroughName" false) (mem "sentinelExternName" false) (mem "setRefName" false) (mem "reverseL" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false) (mem "mapChildExprs" false) (mem "mapDeclBodies" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false) (mem "stripPrefix" false))))
(DTypeSig true "mapExpr" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "mapExpr" ((PVar "f") (PVar "e")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "x")) (EApp (EVar "f") (EApp (EApp (EVar "mapChildExprs") (EVar "go")) (EVar "x"))))) (DoExpr (EApp (EVar "go") (EVar "e")))))
(DTypeSig true "mapDecl" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "mapDecl" ((PVar "f")) (EApp (EVar "mapDeclBodies") (EApp (EVar "mapExpr") (EVar "f"))))
(DTypeSig true "mapProg" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "mapProg" ((PVar "f") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EVar "mapDecl") (EVar "f"))) (EVar "prog")))
(DTypeSig false "callBin" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "callBin" ((PVar "fn") (PVar "a") (PVar "b")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "fn"))) (EVar "a"))) (EVar "b")))
(DTypeSig false "preludeRef" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "preludeRef" ((PVar "n")) (EApp (EVar "EVar") (EApp (EVar "preludeQualified") (EVar "n"))))
(DTypeSig false "callPrelude" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "callPrelude" ((PVar "fn") (PVar "a") (PVar "b")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "fn"))) (EVar "a"))) (EVar "b")))
(DTypeSig false "binOp" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "binOp" ((PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "a")) (EVar "b")) (EVar "unwrittenOp")))
(DTypeSig false "sectionOp" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "sectionOp" ((PVar "at") (PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "OpPlace") (EVar "at")) (EVar "unminted"))))
(DTypeSig false "intLit" (TyFun (TyCon "Int") (TyCon "Expr")))
(DFunDef false "intLit" ((PVar "n")) (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "unminted")) (ELit (LString ""))))
(DTypeSig false "derivedImpl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Decl")))))
(DFunDef false "derivedImpl" ((PVar "iface") (PVar "tyName") (PVar "methods")) (EApp (EApp (EVar "derivedAt") (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EVar "dImplUnresolved") (EVar "True")) (EVar "iface")) (EListLit (EApp (EApp (EVar "tyConUnresolved") (EVar "tyName")) (EVar "None")))) (EListLit)) (EVar "methods"))))
(DTypeSig false "derivedAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "derivedAt" ((PVar "loc") (PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "implSource" (EApp (EVar "DerivedImpl") (EVar "loc"))))))
(DFunDef false "derivedAt" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "binMethod" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "ImplMethod"))))))
(DFunDef false "binMethod" ((PVar "m") (PVar "a") (PVar "b") (PVar "body")) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "m")) (EListLit (EApp (EVar "genPVar") (EVar "a")) (EApp (EVar "genPVar") (EVar "b")))) (EVar "body")))
(DTypeSig false "rewriteSugar" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "rewriteSugar" ((PCon "EGuards" (PVar "arms"))) (EApp (EVar "guardsToCore") (EVar "arms")))
(DFunDef false "rewriteSugar" ((PCon "ESection" (PVar "s"))) (EApp (EApp (EVar "sectionToCore") (EVar "None")) (EVar "s")))
(DFunDef false "rewriteSugar" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "interpToCore") (EVar "parts")))
(DFunDef false "rewriteSugar" ((PCon "EBinOp" (PLit (LString ":=")) (PVar "lhs") (PVar "rhs") PWild)) (EApp (EApp (EApp (EVar "callBin") (EVar "setRefName")) (EVar "lhs")) (EVar "rhs")))
(DFunDef false "rewriteSugar" ((PCon "EIndex" (PVar "a") (PVar "i"))) (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "index"))) (EVar "a")) (EVar "i")))
(DFunDef false "rewriteSugar" ((PCon "ESlice" (PVar "a") (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PVar "hiEx") (EIf (EVar "incl") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "sliceInclusiveEnd")))) (EVar "hi")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "slice")))) (EVar "a"))) (EVar "lo"))) (EVar "hiEx")))))
(DFunDef false "rewriteSugar" ((PAs "lam" (PCon "ELam" (PVar "ps") (PVar "body")))) (EIf (EApp (EApp (EVar "any") (EVar "patHasAnnot")) (EVar "ps")) (EApp (EApp (EVar "eraseLamAnnots") (EVar "ps")) (EVar "body")) (EVar "lam")))
(DFunDef false "rewriteSugar" ((PAs "m" (PCon "EMatch" (PVar "e") (PVar "arms")))) (EIf (EApp (EApp (EVar "any") (EVar "armHasAnnot")) (EVar "arms")) (EApp (EApp (EVar "eraseMatchAnnots") (EVar "e")) (EVar "arms")) (EVar "m")))
(DFunDef false "rewriteSugar" ((PVar "e")) (EVar "e"))
(DTypeSig false "lowerSugar" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "lowerSugar" ((PCon "ELoc" (PVar "l") (PAs "written" (PCon "ESection" PWild)))) (EMatch (EApp (EApp (EVar "mapChildExprs") (EVar "lowerSugar")) (EVar "written")) (arm (PCon "ESection" (PVar "s")) () (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EVar "sectionToCore") (EApp (EVar "Some") (EVar "l"))) (EVar "s")))) (arm (PVar "other") () (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EVar "rewriteSugar") (EVar "other"))))))
(DFunDef false "lowerSugar" ((PVar "e")) (EApp (EVar "rewriteSugar") (EApp (EApp (EVar "mapChildExprs") (EVar "lowerSugar")) (EApp (EVar "shareUpdateBase") (EApp (EVar "rewriteAssignIndex") (EVar "e"))))))
(DTypeSig false "shareUpdateBase" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "shareUpdateBase" ((PAs "e" (PCon "ERecordUpdate" (PVar "base") (PVar "fields") (PVar "r")))) (EIf (EApp (EApp (EVar "copiesBase") (EVar "base")) (EVar "fields")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "updateBaseVar") (EVar "base"))) (DoExpr (EApp (EApp (EVar "letBase") (EVar "base")) (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "rebaseField") (EVar "base")) (EVar "name"))) (EVar "fields"))) (EVar "r"))))) (EVar "e")))
(DFunDef false "shareUpdateBase" ((PAs "e" (PCon "EVariantUpdate" (PVar "c") (PVar "org") (PVar "base") (PVar "fields")))) (EIf (EApp (EApp (EVar "copiesBase") (EVar "base")) (EVar "fields")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "updateBaseVar") (EVar "base"))) (DoExpr (EApp (EApp (EVar "letBase") (EVar "base")) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "c")) (EVar "org")) (EVar "name")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "rebaseField") (EVar "base")) (EVar "name"))) (EVar "fields")))))) (EVar "e")))
(DFunDef false "shareUpdateBase" ((PVar "e")) (EVar "e"))
(DTypeSig false "letBase" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "letBase" ((PVar "base") (PVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "updateBaseName")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "base")) (EVar "body")))
(DTypeSig false "updateBaseName" (TyCon "String"))
(DFunDef false "updateBaseName" () (EApp (EApp (EVar "genName") (ELit (LString "upd"))) (ELit (LString "base"))))
(DTypeSig false "updateBaseVar" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "updateBaseVar" ((PCon "ELoc" (PVar "loc") PWild)) (EApp (EApp (EVar "ELoc") (EVar "loc")) (EApp (EVar "EVar") (EVar "updateBaseName"))))
(DFunDef false "updateBaseVar" (PWild) (EApp (EVar "EVar") (EVar "updateBaseName")))
(DTypeSig false "copiesBase" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Bool"))))
(DFunDef false "copiesBase" ((PVar "base") (PVar "fields")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNamePath") (EVar "base"))) (EApp (EApp (EVar "any") (EApp (EVar "isPathThrough") (EVar "base"))) (EVar "fields"))))
(DTypeSig false "isNamePath" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNamePath" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "EFieldAccess" PWild (PLit (LString "value")) PWild) () (EVar "False")) (arm (PCon "EFieldAccess" (PVar "inner") PWild PWild) () (EApp (EVar "isNamePath") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "rebaseField" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign")))))
(DFunDef false "rebaseField" ((PVar "base") (PVar "name") (PVar "field")) (EIf (EApp (EApp (EVar "isPathThrough") (EVar "base")) (EVar "field")) (EApp (EApp (EVar "rebasePath") (EVar "name")) (EVar "field")) (EVar "field")))
(DTypeSig false "rebasePath" (TyFun (TyCon "Expr") (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign"))))
(DFunDef false "rebasePath" ((PVar "name") (PCon "FieldAssign" (PVar "f") (PCon "ERecordUpdate" (PAs "access" (PCon "EFieldAccess" PWild (PVar "step") (PVar "ev"))) (PVar "inner") (PVar "r")))) (EBlock (DoLet false false (PVar "access2") (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "name")) (EVar "step")) (EVar "ev"))) (DoExpr (EApp (EApp (EVar "FieldAssign") (EVar "f")) (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "access2")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "rebaseField") (EVar "access")) (EVar "access2"))) (EVar "inner"))) (EVar "r"))))))
(DFunDef false "rebasePath" (PWild (PVar "field")) (EVar "field"))
(DTypeSig false "rewriteAssignIndex" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "rewriteAssignIndex" ((PCon "EBinOp" (PLit (LString ":=")) (PVar "lhs") (PVar "v") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "assignIndexLhs") (EApp (EVar "stripLocE") (EVar "lhs"))) (EVar "lhs")) (EVar "v")) (EVar "r")))
(DFunDef false "rewriteAssignIndex" ((PVar "e")) (EVar "e"))
(DTypeSig false "assignIndexLhs" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "OpPlace") (TyCon "Expr"))))))
(DFunDef false "assignIndexLhs" ((PCon "EIndex" (PVar "a") (PVar "i")) PWild (PVar "v") PWild) (EApp (EApp (EVar "EApp") (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "setIndex"))) (EVar "a")) (EVar "i"))) (EVar "v")))
(DFunDef false "assignIndexLhs" (PWild (PVar "lhs") (PVar "v") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString ":="))) (EVar "lhs")) (EVar "v")) (EVar "r")))
(DTypeSig false "guardsToCore" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Expr")))
(DFunDef false "guardsToCore" ((PList)) (EVar "fallthrough"))
(DFunDef false "guardsToCore" ((PCons (PCon "GuardArm" (PVar "quals") (PVar "body")) (PVar "rest"))) (EApp (EApp (EApp (EVar "armChain") (EVar "quals")) (EVar "body")) (EApp (EVar "guardsToCore") (EVar "rest"))))
(DTypeSig false "fallthrough" (TyCon "Expr"))
(DFunDef false "fallthrough" () (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "fallthroughName"))) (EApp (EVar "ELit") (EVar "LUnit"))))
(DTypeSig false "armChain" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "armChain" ((PList) (PVar "body") PWild) (EVar "body"))
(DFunDef false "armChain" ((PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "qs")) (PVar "body") (PVar "els")) (EApp (EApp (EVar "eraseMatchAnnots") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "qs")) (EVar "body")) (EApp (EApp (EApp (EVar "Arm") (EVar "guardMiss")) (EListLit)) (EVar "els")))))
(DFunDef false "armChain" ((PVar "quals") (PVar "body") (PVar "els")) (EMatch (EApp (EVar "allConditions") (EVar "quals")) (arm (PCon "Some" (PVar "conditions")) () (EApp (EApp (EApp (EVar "EIf") (EApp (EVar "andAll") (EVar "conditions"))) (EVar "body")) (EVar "els"))) (arm (PCon "None") () (EApp (EApp (EVar "eraseMatchAnnots") (EApp (EVar "ELit") (EVar "LUnit"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "quals")) (EVar "body")) (EApp (EApp (EApp (EVar "Arm") (EVar "guardMiss")) (EListLit)) (EVar "els")))))))
(DTypeSig false "allConditions" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "allConditions" ((PVar "quals")) (EApp (EApp (EVar "traverse") (EVar "condition")) (EVar "quals")))
(DTypeSig false "condition" (TyFun (TyCon "Guard") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "condition" ((PCon "GBool" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "condition" ((PCon "GBind" PWild PWild)) (EVar "None"))
(DTypeSig false "eraseLamAnnots" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "eraseLamAnnots" ((PVar "ps") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") PWild) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "ELam") (EVar "ps2")) (EApp (EApp (EVar "annotChecks") (EVar "checks")) (EVar "body"))))))
(DTypeSig false "eraseMatchAnnots" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Expr"))))
(DFunDef false "eraseMatchAnnots" ((PVar "e") (PVar "arms")) (EIf (EApp (EApp (EVar "any") (EVar "armHasAnnot")) (EVar "arms")) (EApp (EApp (EVar "EMatch") (EVar "e")) (EApp (EApp (EVar "map") (EVar "eraseArmAnnots")) (EVar "arms"))) (EApp (EApp (EVar "EMatch") (EVar "e")) (EVar "arms"))))
(DTypeSig false "armHasAnnot" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armHasAnnot" ((PCon "Arm" (PVar "p") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "patHasAnnot") (EVar "p")) (EApp (EApp (EVar "any") (EVar "guardHasAnnot")) (EVar "gs"))))
(DTypeSig false "guardHasAnnot" (TyFun (TyCon "Guard") (TyCon "Bool")))
(DFunDef false "guardHasAnnot" ((PCon "GBind" (PVar "p") PWild)) (EApp (EVar "patHasAnnot") (EVar "p")))
(DFunDef false "guardHasAnnot" ((PCon "GBool" PWild)) (EVar "False"))
(DTypeSig false "eraseArmAnnots" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseArmAnnots" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "checks") (PVar "n")) (EApp (EApp (EVar "annotsOut") (EVar "p")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EVar "p2")) (EApp (EApp (EVar "guardsAnnotsOut") (EVar "gs")) (EVar "n"))) (EApp (EApp (EVar "annotChecks") (EVar "checks")) (EVar "body"))))))
(DTypeSig false "guardsAnnotsOut" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Guard")))))
(DFunDef false "guardsAnnotsOut" ((PList) PWild) (EListLit))
(DFunDef false "guardsAnnotsOut" ((PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "n")) (EIf (EApp (EVar "patHasAnnot") (EVar "p")) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "p")) (EVar "n"))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p2")) (EVar "e")) (EBinOp "::" (EApp (EVar "annotGuard") (EVar "checks")) (EApp (EApp (EVar "guardsAnnotsOut") (EVar "rest")) (EVar "n2")))))) (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p")) (EVar "e")) (EApp (EApp (EVar "guardsAnnotsOut") (EVar "rest")) (EVar "n")))))
(DFunDef false "guardsAnnotsOut" ((PCons (PVar "g") (PVar "rest")) (PVar "n")) (EBinOp "::" (EVar "g") (EApp (EApp (EVar "guardsAnnotsOut") (EVar "rest")) (EVar "n"))))
(DTypeSig false "annotName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "annotName" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "$annot$")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "$"))))
(DTypeSig false "genName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "genName" ((PVar "family") (PVar "stem")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ""))))
(DTypeSig false "secA" (TyCon "String"))
(DFunDef false "secA" () (EApp (EApp (EVar "genName") (ELit (LString "sec"))) (ELit (LString "a"))))
(DTypeSig false "secB" (TyCon "String"))
(DFunDef false "secB" () (EApp (EApp (EVar "genName") (ELit (LString "sec"))) (ELit (LString "b"))))
(DTypeSig false "secS" (TyCon "String"))
(DFunDef false "secS" () (EApp (EApp (EVar "genName") (ELit (LString "sec"))) (ELit (LString "s"))))
(DTypeSig false "doX" (TyCon "String"))
(DFunDef false "doX" () (EApp (EApp (EVar "genName") (ELit (LString "do"))) (ELit (LString "x"))))
(DTypeSig false "derX" (TyCon "String"))
(DFunDef false "derX" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "x"))))
(DTypeSig false "derY" (TyCon "String"))
(DFunDef false "derY" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "y"))))
(DTypeSig false "derA" (TyCon "String"))
(DFunDef false "derA" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "a"))))
(DTypeSig false "derB" (TyCon "String"))
(DFunDef false "derB" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "b"))))
(DTypeSig false "derC" (TyCon "String"))
(DFunDef false "derC" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "c"))))
(DTypeSig false "genPVar" (TyFun (TyCon "String") (TyCon "Pat")))
(DFunDef false "genPVar" ((PVar "name")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))
(DTypeSig false "annotsOut" (TyFun (TyCon "Pat") (TyFun (TyCon "Int") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "annotsOut" ((PCon "PAnn" (PVar "q") (PVar "t")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoExpr (EMatch (EVar "q2") (arm (PCon "PVar" (PVar "x") (PVar "at") PWild) () (ETuple (EVar "q2") (EBinOp "++" (EVar "checks") (EListLit (EApp (EApp (EApp (EVar "annotCheck") (EVar "x")) (EVar "at")) (EVar "t")))) (EVar "n2"))) (arm (PCon "PAs" (PVar "x") (PVar "at") PWild PWild) () (ETuple (EVar "q2") (EBinOp "++" (EVar "checks") (EListLit (EApp (EApp (EApp (EVar "annotCheck") (EVar "x")) (EVar "at")) (EVar "t")))) (EVar "n2"))) (arm PWild () (EBlock (DoLet false false (PVar "v") (EApp (EVar "annotName") (EVar "n2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EVar "q2")) (EBinOp "++" (EVar "checks") (EListLit (EApp (EApp (EApp (EVar "annotCheck") (EVar "v")) (EVar "noDeclLoc")) (EVar "t")))) (EBinOp "+" (EVar "n2") (ELit (LInt 1)))))))))))
(DFunDef false "annotsOut" ((PCon "PLoc" (PVar "l") (PVar "q")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EVar "placedPat") (EVar "l")) (EVar "q2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PCons" (PVar "h") (PVar "tl")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "h2") (PVar "c1") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EVar "h")) (EVar "n"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "tl")) (EVar "n1"))) (DoExpr (ETuple (EApp (EApp (EVar "PCons") (EVar "h2")) (EVar "t2")) (EBinOp "++" (EVar "c1") (EVar "c2")) (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PTuple" (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (ETuple (EApp (EVar "PTuple") (EVar "ps2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PList" (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (ETuple (EApp (EVar "PList") (EVar "ps2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "q")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EVar "q2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "POr" (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (EIf (EBinOp "==" (EVar "n2") (EVar "n")) (ETuple (EApp (EVar "POr") (EVar "ps2")) (EVar "checks") (EVar "n2")) (EApp (EApp (EVar "orAnnotsOut") (EVar "ps")) (EVar "n"))))))
(DFunDef false "annotsOut" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "fieldAnnotsOut") (EVar "fields")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EVar "fs2")) (EVar "open")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PVar "p") (PVar "n")) (ETuple (EVar "p") (EListLit) (EVar "n")))
(DTypeSig false "annotsOutOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "annotsOutOf" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "annotsOutOf" ((PCons (PVar "p") (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EVar "p")) (EVar "n"))) (DoLet false false (PTuple (PVar "ps2") (PVar "c2") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n1"))) (DoExpr (ETuple (EBinOp "::" (EVar "p2") (EVar "ps2")) (EBinOp "++" (EVar "c1") (EVar "c2")) (EVar "n2")))))
(DTypeSig false "fieldAnnotsOut" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "fieldAnnotsOut" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "fieldAnnotsOut" ((PCons (PCon "RecPatField" (PVar "k") (PVar "l") (PVar "bid") (PCon "Some" (PVar "q"))) (PVar "rest")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "c1") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2") (PVar "n2")) (EApp (EApp (EVar "fieldAnnotsOut") (EVar "rest")) (EVar "n1"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "q2"))) (EVar "rest2")) (EBinOp "++" (EVar "c1") (EVar "c2")) (EVar "n2")))))
(DFunDef false "fieldAnnotsOut" ((PCons (PVar "f") (PVar "rest")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "fieldAnnotsOut") (EVar "rest")) (EVar "n"))) (DoExpr (ETuple (EBinOp "::" (EVar "f") (EVar "rest2")) (EVar "checks") (EVar "n2")))))
(DTypeSig false "orAnnotsOut" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "orAnnotsOut" ((PVar "ps") (PVar "n")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "annotName") (EVar "n"))) (DoLet false false (PTuple (PVar "arms") (PVar "n2")) (EApp (EApp (EVar "orCheckArms") (EApp (EApp (EVar "filter") (EVar "patHasAnnot")) (EVar "ps"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "check") (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "v"))) (EBinOp "++" (EVar "arms") (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "POr") (EApp (EApp (EVar "flatMap") (EVar "orAlternatives")) (EVar "ps")))) (EListLit (EVar "check")) (EVar "n2")))))
(DTypeSig false "orCheckArms" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Int")))))
(DFunDef false "orCheckArms" ((PList) (PVar "n")) (ETuple (EListLit) (EVar "n")))
(DFunDef false "orCheckArms" ((PCons (PVar "p") (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q") (PVar "checks") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EApp (EVar "dropBinders") (EVar "p"))) (EVar "n"))) (DoLet false false (PTuple (PVar "arms") (PVar "n2")) (EApp (EApp (EVar "orCheckArms") (EVar "ps")) (EVar "n1"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "Arm") (EVar "q")) (EListLit (EApp (EVar "annotGuard") (EVar "checks")))) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "arms")) (EVar "n2")))))
(DTypeSig false "orAlternatives" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orAlternatives" ((PVar "p")) (EMatch (EApp (EVar "stripLocP") (EApp (EVar "dropAnnots") (EVar "p"))) (arm (PCon "POr" (PVar "qs")) () (EVar "qs")) (arm (PVar "q") () (EListLit (EVar "q")))))
(DTypeSig false "dropAnnots" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "dropAnnots" ((PCon "PAnn" (PVar "q") PWild)) (EApp (EVar "dropAnnots") (EVar "q")))
(DFunDef false "dropAnnots" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "dropAnnots")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PCons" (PVar "h") (PVar "tl"))) (EApp (EApp (EVar "PCons") (EApp (EVar "dropAnnots") (EVar "h"))) (EApp (EVar "dropAnnots") (EVar "tl"))))
(DFunDef false "dropAnnots" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "dropAnnots")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "dropAnnots")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PLoc" (PVar "l") (PVar "q"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EVar "dropAnnots") (EVar "q"))))
(DFunDef false "dropAnnots" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "q"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "dropAnnots") (EVar "q"))))
(DFunDef false "dropAnnots" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "flatMap") (EVar "orAlternatives")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "dropFieldAnnots")) (EVar "fields"))) (EVar "open")))
(DFunDef false "dropAnnots" ((PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig false "dropFieldAnnots" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "dropFieldAnnots" ((PCon "RecPatField" (PVar "k") (PVar "l") (PVar "bid") (PCon "Some" (PVar "q")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EApp (EVar "dropAnnots") (EVar "q")))))
(DFunDef false "dropFieldAnnots" ((PVar "f")) (EVar "f"))
(DTypeSig false "dropBinders" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "dropBinders" ((PCon "PVar" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "dropBinders" ((PCon "PAs" PWild PWild PWild (PVar "q"))) (EApp (EVar "dropBinders") (EVar "q")))
(DFunDef false "dropBinders" ((PCon "PLoc" (PVar "l") (PVar "q"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EVar "dropBinders") (EVar "q"))))
(DFunDef false "dropBinders" ((PCon "PAnn" (PVar "q") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "dropBinders") (EVar "q"))) (EVar "t")))
(DFunDef false "dropBinders" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "PCons" (PVar "h") (PVar "tl"))) (EApp (EApp (EVar "PCons") (EApp (EVar "dropBinders") (EVar "h"))) (EApp (EVar "dropBinders") (EVar "tl"))))
(DFunDef false "dropBinders" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "dropFieldBinders")) (EVar "fields"))) (EVar "open")))
(DFunDef false "dropBinders" ((PAs "p" (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig false "dropFieldBinders" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "dropFieldBinders" ((PCon "RecPatField" (PVar "k") (PVar "l") PWild (PCon "Some" (PVar "q")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EVar "dropBinders") (EVar "q")))))
(DFunDef false "dropFieldBinders" ((PCon "RecPatField" (PVar "k") (PVar "l") PWild (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "noBinderId")) (EApp (EVar "Some") (EVar "PWild"))))
(DTypeSig false "annotCheck" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Ty") (TyCon "Expr")))))
(DFunDef false "annotCheck" ((PVar "v") (PVar "at") (PVar "t")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EIf (EBinOp "==" (EVar "at") (EVar "noDeclLoc")) (EVar "None") (EApp (EVar "Some") (EVar "at"))))) (DoExpr (EApp (EApp (EVar "locatedAt") (EVar "site")) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EVar "locatedAt") (EApp (EApp (EVar "map") (EVar "startOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "v")))) (EVar "t"))))))
(DTypeSig false "annotChecks" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "annotChecks" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "annotChecks" ((PCons (PVar "check") (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EVar "PWild")) (EVar "check")) (EApp (EApp (EVar "annotChecks") (EVar "rest")) (EVar "body"))))
(DTypeSig false "annotGuard" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Guard")))
(DFunDef false "annotGuard" ((PVar "checks")) (EApp (EVar "GBool") (EApp (EApp (EVar "annotChecks") (EVar "checks")) (EApp (EVar "ELit") (EApp (EVar "LBool") (EVar "True"))))))
(DTypeSig false "sectionToCore" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Section") (TyCon "Expr"))))
(DFunDef false "sectionToCore" ((PVar "site") (PCon "SecBare" (PVar "op") (PVar "at"))) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "secA")) (EApp (EVar "genPVar") (EVar "secB")))) (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "at")) (EVar "op")) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EVar "map") (EVar "startOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secA")))) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EVar "map") (EVar "endOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secB"))))))
(DFunDef false "sectionToCore" ((PVar "site") (PCon "SecRight" (PVar "op") (PVar "e") (PVar "at"))) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "secS")))) (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "at")) (EVar "op")) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EVar "map") (EVar "startOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secS")))) (EVar "e"))))
(DFunDef false "sectionToCore" ((PVar "site") (PCon "SecLeft" (PVar "e") (PVar "op") (PVar "at"))) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "secS")))) (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "at")) (EVar "op")) (EVar "e")) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EVar "map") (EVar "endOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secS"))))))
(DTypeSig false "startOf" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "startOf" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col")))
(DTypeSig false "endOf" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "endOf" ((PCon "Loc" (PVar "file") PWild PWild (PVar "line") (PVar "col"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col")))
(DTypeSig false "interpToCore" (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyCon "Expr")))
(DFunDef false "interpToCore" ((PVar "parts")) (EApp (EVar "concatStrings") (EApp (EApp (EVar "map") (EVar "interpPartToExpr")) (EVar "parts"))))
(DTypeSig false "interpPartToExpr" (TyFun (TyCon "InterpPart") (TyCon "Expr")))
(DFunDef false "interpPartToExpr" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "s"))))
(DFunDef false "interpPartToExpr" ((PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "display")))) (EVar "e")))
(DTypeSig false "concatStrings" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "concatStrings" ((PList)) (EApp (EVar "ELit") (EApp (EVar "LString") (ELit (LString "")))))
(DFunDef false "concatStrings" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "concatStrings" ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "concatLeft") (EVar "first")) (EVar "rest")))
(DTypeSig false "concatLeft" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "concatLeft" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "concatLeft" ((PVar "acc") (PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "concatLeft") (EApp (EApp (EApp (EVar "binOp") (ELit (LString "++"))) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "rewriteDo" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "rewriteDo" ((PCon "EDo" (PVar "deferred") (PVar "stmts"))) (EApp (EApp (EVar "wrapDoOrigin") (EVar "stmts")) (EApp (EApp (EVar "lowerDo") (EVar "deferred")) (EVar "stmts"))))
(DFunDef false "rewriteDo" ((PVar "e")) (EVar "e"))
(DTypeSig true "notationMethods" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "notationMethods" ((PLit (LString "<-"))) (EListLit (ELit (LString "andThen")) (ELit (LString "deferThen"))))
(DFunDef false "notationMethods" ((PLit (LString "do"))) (EListLit (ELit (LString "andThen")) (ELit (LString "pure"))))
(DFunDef false "notationMethods" ((PLit (LString "defer"))) (EListLit (ELit (LString "deferThen")) (ELit (LString "deferPure"))))
(DFunDef false "notationMethods" ((PLit (LString "["))) (EListLit (ELit (LString "index")) (ELit (LString "setIndex")) (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString "]"))) (EListLit (ELit (LString "index")) (ELit (LString "setIndex")) (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString ".."))) (EListLit (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString "..="))) (EListLit (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString ":="))) (EListLit (ELit (LString "setIndex"))))
(DFunDef false "notationMethods" ((PLit (LString "{"))) (EListLit (ELit (LString "fromEntries"))))
(DFunDef false "notationMethods" ((PLit (LString "}"))) (EListLit (ELit (LString "fromEntries"))))
(DFunDef false "notationMethods" ((PVar "token")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "\\{"))) (EVar "token")) (EBinOp "==" (EVar "token") (ELit (LString "\"")))) (EBinOp "==" (EVar "token") (ELit (LString "\"\"\"")))) (EListLit (ELit (LString "display")) (ELit (LString "append"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bindMethodName" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "bindMethodName" ((PCon "True")) (ELit (LString "deferThen")))
(DFunDef false "bindMethodName" ((PCon "False")) (ELit (LString "andThen")))
(DTypeSig false "pureMethodName" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "pureMethodName" ((PCon "True")) (ELit (LString "deferPure")))
(DFunDef false "pureMethodName" ((PCon "False")) (ELit (LString "pure")))
(DTypeSig false "wrapDoOrigin" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "wrapDoOrigin" ((PList (PCon "DoExpr" PWild)) (PVar "lowered")) (EVar "lowered"))
(DFunDef false "wrapDoOrigin" ((PVar "stmts") (PVar "lowered")) (EMatch (EApp (EVar "firstDoStmtLoc") (EVar "stmts")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "lowered"))) (arm (PCon "None") () (EVar "lowered"))))
(DTypeSig false "firstDoStmtLoc" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstDoStmtLoc" ((PList)) (EVar "None"))
(DFunDef false "firstDoStmtLoc" ((PCons (PVar "s") (PVar "rest"))) (EMatch (EApp (EVar "doStmtLoc") (EVar "s")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "firstDoStmtLoc") (EVar "rest")))))
(DTypeSig false "doStmtLoc" (TyFun (TyCon "DoStmt") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "doStmtLoc" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprLoc") (EVar "e")))
(DFunDef false "doStmtLoc" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "exprLoc") (EVar "e")))
(DFunDef false "doStmtLoc" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "exprLoc") (EVar "e")))
(DFunDef false "doStmtLoc" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprLoc") (EVar "e")))
(DTypeSig false "exprLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "exprLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "exprLoc") (EVar "f")))
(DFunDef false "exprLoc" (PWild) (EVar "None"))
(DTypeSig false "lowerDo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Expr"))))
(DFunDef false "lowerDo" (PWild (PList (PCon "DoExpr" (PVar "e")))) (EVar "e"))
(DFunDef false "lowerDo" ((PVar "d") (PList (PCon "DoBind" (PVar "pat") (PVar "e")))) (EApp (EApp (EApp (EApp (EVar "callAndThen") (EVar "d")) (EVar "e")) (EVar "pat")) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EApp (EVar "pureMethodName") (EVar "d")))) (EApp (EVar "ELit") (EVar "LUnit")))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "callAndThen") (EVar "d")) (EVar "e")) (EVar "PWild")) (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest"))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PCon "DoBind" (PVar "pat") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "callAndThen") (EVar "d")) (EVar "e")) (EVar "pat")) (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest"))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PCon "DoLet" PWild (PVar "isFun") (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "site")) (EVar "isFun")) (EVar "pat")) (EVar "e")) (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest")))) (DoExpr (EMatch (EVar "site") (arm (PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0))) () (EVar "lowered")) (arm PWild () (EApp (EApp (EVar "locatedAt") (EApp (EVar "doResultLoc") (EVar "rest"))) (EVar "lowered")))))))
(DFunDef false "lowerDo" (PWild (PList (PAs "s" (PCon "DoAssign" PWild PWild)))) (EApp (EVar "EBlock") (EListLit (EVar "s"))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PAs "s" (PCon "DoAssign" PWild PWild)) (PVar "rest"))) (EApp (EVar "EBlock") (EListLit (EVar "s") (EApp (EVar "DoExpr") (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest"))))))
(DFunDef false "lowerDo" (PWild PWild) (EVar "fallthrough"))
(DTypeSig false "doResultLoc" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "doResultLoc" ((PCons (PCon "DoLet" PWild PWild PWild PWild PWild) (PVar "rest"))) (EApp (EVar "doResultLoc") (EVar "rest")))
(DFunDef false "doResultLoc" ((PCons (PCon "DoExpr" (PVar "e")) PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "doResultLoc" ((PCons (PCon "DoBind" PWild (PVar "e")) PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "doResultLoc" (PWild) (EVar "None"))
(DTypeSig false "locatedAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "locatedAt" ((PCon "Some" (PVar "l")) (PVar "e")) (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")))
(DFunDef false "locatedAt" ((PCon "None") (PVar "e")) (EVar "e"))
(DTypeSig true "exprSpanLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprSpanLoc" ((PVar "e")) (EApp (EVar "joinLocs") (EApp (EApp (EVar "outerLocs") (EVar "e")) (EListLit))))
(DTypeSig true "joinLocs" (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "joinLocs" ((PList)) (EVar "None"))
(DFunDef false "joinLocs" ((PCons (PVar "l") (PVar "ls"))) (EApp (EVar "Some") (EApp (EApp (EVar "widenLocs") (EVar "l")) (EVar "ls"))))
(DTypeSig false "widenLocs" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyCon "Loc"))))
(DFunDef false "widenLocs" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "widenLocs" ((PVar "acc") (PCons (PVar "l") (PVar "ls"))) (EApp (EApp (EVar "widenLocs") (EApp (EApp (EVar "widenLoc") (EVar "acc")) (EVar "l"))) (EVar "ls")))
(DTypeSig false "widenLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "widenLoc" ((PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (PCon "Loc" PWild (PVar "sl2") (PVar "sc2") (PVar "el2") (PVar "ec2"))) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "bc")) (EIf (EBinOp "||" (EBinOp "<" (EVar "sl2") (EVar "sl")) (EBinOp "&&" (EBinOp "==" (EVar "sl2") (EVar "sl")) (EBinOp "<" (EVar "sc2") (EVar "sc")))) (ETuple (EVar "sl2") (EVar "sc2")) (ETuple (EVar "sl") (EVar "sc")))) (DoLet false false (PTuple (PVar "xl") (PVar "xc")) (EIf (EBinOp "||" (EBinOp ">" (EVar "el2") (EVar "el")) (EBinOp "&&" (EBinOp "==" (EVar "el2") (EVar "el")) (EBinOp ">" (EVar "ec2") (EVar "ec")))) (ETuple (EVar "el2") (EVar "ec2")) (ETuple (EVar "el") (EVar "ec")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "bl")) (EVar "bc")) (EVar "xl")) (EVar "xc")))))
(DTypeSig false "outerLocs" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "Loc")))))
(DFunDef false "outerLocs" ((PCon "ELoc" (PVar "l") PWild) (PVar "acc")) (EBinOp "::" (EVar "l") (EVar "acc")))
(DFunDef false "outerLocs" ((PCon "EDoOrigin" (PVar "l") PWild) (PVar "acc")) (EBinOp "::" (EVar "l") (EVar "acc")))
(DFunDef false "outerLocs" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EVar "outerLocs") (EVar "f")) (EApp (EApp (EVar "outerLocs") (EVar "x")) (EVar "acc"))))
(DFunDef false "outerLocs" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EVar "outerLocs") (EVar "a")) (EApp (EApp (EVar "outerLocs") (EVar "b")) (EVar "acc"))))
(DFunDef false "outerLocs" ((PCon "EFieldAccess" (PVar "r") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "outerLocs") (EVar "r")) (EVar "acc")))
(DFunDef false "outerLocs" ((PVar "e") (PVar "acc")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EVar "acc"))) (DoLet false false PWild (EApp (EApp (EVar "mapChildExprs") (ELam ((PVar "child")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EApp (EVar "outerLocs") (EVar "child")) (EFieldAccess (EVar "found") "value")))) (DoExpr (EVar "child"))))) (EVar "e"))) (DoExpr (EFieldAccess (EVar "found") "value"))))
(DTypeSig false "callAndThen" (TyFun (TyCon "Bool") (TyFun (TyCon "Expr") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "callAndThen" ((PVar "d") (PVar "e") (PVar "pat") (PVar "body")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "exprSpanLoc") (EVar "e"))) (DoLet false false (PVar "cont") (EApp (EApp (EApp (EVar "doCont") (EVar "site")) (EVar "pat")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "locatedAt") (EVar "site")) (EMatch (EApp (EVar "exprLoc") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EVar "preludeRef") (EApp (EVar "bindMethodName") (EVar "d"))))) (EVar "e"))) (EVar "cont"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "callPrelude") (EApp (EVar "bindMethodName") (EVar "d"))) (EVar "e")) (EVar "cont"))))))))
(DTypeSig false "doCont" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "doCont" (PWild (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EVar "pat"))) (EVar "body")))
(DFunDef false "doCont" (PWild (POr (PCon "PWild") (PCon "PLoc" PWild (PCon "PWild"))) (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EVar "PWild"))) (EVar "body")))
(DFunDef false "doCont" ((PVar "site") (PVar "pat") (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "doX")))) (EApp (EApp (EVar "locatedAt") (EVar "site")) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "doX"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EVar "body")))))))
(DTypeSig false "expandDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "expandDecl" ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataDerives" (PVar "derives"))) false))) (EBinOp "::" (EVariantUpdate "DData" (EVar "d") ((fa "dataDerives" (EListLit)))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "appliedParams") (EVar "params")) (EVar "variants"))) (EApp (EApp (EVar "deriveImpls") (EApp (EApp (EApp (EApp (EVar "deriveForData") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "variants"))) (EVar "derives")) (EListLit))))
(DFunDef false "expandDecl" ((PAs "d" (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false))) (EBinOp "::" (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeDerives" (EListLit)))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "appliedParams") (EVar "params")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty"))))))) (EApp (EApp (EVar "deriveImpls") (EApp (EApp (EApp (EApp (EApp (EVar "deriveForNewtype") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty"))) (EVar "derives")) (EListLit))))
(DFunDef false "expandDecl" ((PVar "d")) (EListLit (EVar "d")))
(DTypeSig false "deriveImpls" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "deriveImpls" (PWild (PList)) (EListLit))
(DFunDef false "deriveImpls" ((PVar "f") (PCons (PCon "DeriveRef" (PVar "name") (PVar "loc")) (PVar "ds"))) (EMatch (EApp (EVar "f") (EVar "name")) (arm (PCon "Some" (PVar "gen")) () (EBinOp "::" (EApp (EApp (EVar "derivedAt") (EVar "loc")) (EVar "gen")) (EApp (EApp (EVar "deriveImpls") (EVar "f")) (EVar "ds")))) (arm (PCon "None") () (EApp (EApp (EVar "deriveImpls") (EVar "f")) (EVar "ds")))))
(DTypeSig true "dataDerivers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Decl")))))))))
(DFunDef false "dataDerivers" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "variants")) (EListLit (ETuple (ELit (LString "Eq")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveEqData") (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Ord")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveOrdData") (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Debug")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EApp (EApp (EVar "deriveShowData") (ELit (LString "Debug"))) (ELit (LString "debug"))) (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Display")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EApp (EApp (EVar "deriveShowData") (ELit (LString "Display"))) (ELit (LString "display"))) (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Generic")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveGenericData") (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Hashable")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveHashData") (EVar "name")) (EVar "variants")))))))
(DTypeSig false "lookupDeriver" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "Decl")))))
(DFunDef false "lookupDeriver" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupDeriver" ((PVar "n") (PCons (PTuple (PVar "k") (PVar "f")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "k")) (EApp (EVar "Some") (EApp (EVar "f") (ELit LUnit))) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupDeriver") (EVar "n")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "deriveForData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "deriveForData" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "iface")) (EApp (EApp (EVar "lookupDeriver") (EVar "iface")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "variants"))))
(DTypeSig true "newtypeDerivers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Decl"))))))))))
(DFunDef false "newtypeDerivers" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "con") (PVar "fty")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))))
(DTypeSig false "deriveForNewtype" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Decl")))))))))
(DFunDef false "deriveForNewtype" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "con") (PVar "fty") (PVar "iface")) (EApp (EApp (EVar "lookupDeriver") (EVar "iface")) (EApp (EApp (EApp (EApp (EApp (EVar "newtypeDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty"))))
(DTypeSig true "checkDerives" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "checkDerives" ((PVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "declDeriveErrors")) (EVar "decls")))
(DTypeSig false "declDeriveErrors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "declDeriveErrors" ((PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataDerives" (PVar "derives"))) false)) (EMatch (EVar "derives") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "supported") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "variants")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "unknownDerive") (EVar "name")) (EVar "supported"))) (EVar "derives")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "appliedParamDerive") (EVar "name")) (EVar "supported")) (EApp (EApp (EVar "appliedParams") (EVar "params")) (EVar "variants")))) (EVar "derives"))))))))
(DFunDef false "declDeriveErrors" ((PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false)) (EMatch (EVar "derives") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "supported") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EApp (EVar "newtypeDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty")))) (DoLet false false (PVar "applied") (EApp (EApp (EVar "appliedParams") (EVar "params")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty"))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "unknownDerive") (EVar "name")) (EVar "supported"))) (EVar "derives")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "appliedParamDerive") (EVar "name")) (EVar "supported")) (EVar "applied"))) (EVar "derives"))))))))
(DFunDef false "declDeriveErrors" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declDeriveErrors") (EVar "d")))
(DFunDef false "declDeriveErrors" (PWild) (EListLit))
(DTypeSig false "unknownDerive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeriveRef") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "unknownDerive" ((PVar "tyName") (PVar "supported") (PCon "DeriveRef" (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "supported")) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (EApp (EApp (EApp (EVar "cannotDeriveMsg") (EVar "tyName")) (EVar "supported")) (EVar "n")) (EVar "loc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "appliedParamDerive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeriveRef") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "appliedParamDerive" ((PVar "tyName") (PVar "supported") (PCons (PVar "p") PWild) (PCon "DeriveRef" (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "supported")) (EListLit (ETuple (EApp (EApp (EApp (EVar "appliedParamMsg") (EVar "tyName")) (EVar "n")) (EVar "p")) (EVar "loc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appliedParamDerive" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "appliedParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "appliedParamMsg" ((PVar "tyName") (PVar "n") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot derive `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "`: a field applies the parameter `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` to arguments, and a derived impl asks `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` of each parameter alone; write `impl "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString " …)` by hand, with a `requires` on that field's type"))))
(DTypeSig false "appliedParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "appliedParams" ((PVar "params") (PVar "variants")) (EApp (EApp (EVar "flatMap") (EApp (EVar "appliedIn") (EVar "params"))) (EApp (EApp (EVar "flatMap") (EVar "variantFieldTys")) (EVar "variants"))))
(DTypeSig false "appliedIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyApp" (PCon "TyVar" (PVar "p")) (PVar "x"))) (EBinOp "++" (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "params")) (EListLit (EVar "p")) (EListLit)) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "x"))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "f")) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "x"))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "a")) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "b"))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "appliedIn") (EVar "params"))) (EVar "ts")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" (PWild (POr (PCon "TyVar" PWild) (PRec "TyCon" () false) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "cannotDeriveMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "cannotDeriveMsg" ((PVar "tyName") (PVar "supported") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot derive `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "`; supported: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "supported")))) (ELit (LString ""))))
(DTypeSig false "applyDeriveParams" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "applyDeriveParams" ((PVar "name") (PVar "params") (PVar "kinds") (PAs "d" (PRec "DImpl" ((rf "iface" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "tys" (EListLit (EApp (EApp (EVar "appliedHead") (EVar "name")) (EVar "params")))) (fa "reqs" (EApp (EApp (EVar "paramRequires") (EVar "iface")) (EApp (EApp (EVar "typeKindedParams") (EVar "params")) (EVar "kinds")))))))
(DFunDef false "applyDeriveParams" (PWild PWild PWild (PVar "d")) (EVar "d"))
(DTypeSig true "typeKindedParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typeKindedParams" ((PCons PWild (PVar "ps")) (PCons (PCon "Some" (PCon "KindEffect")) (PVar "ks"))) (EApp (EApp (EVar "typeKindedParams") (EVar "ps")) (EVar "ks")))
(DFunDef false "typeKindedParams" ((PCons PWild (PVar "ps")) (PCons (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) (PVar "ks"))) (EApp (EApp (EVar "typeKindedParams") (EVar "ps")) (EVar "ks")))
(DFunDef false "typeKindedParams" ((PCons (PVar "p") (PVar "ps")) (PCons PWild (PVar "ks"))) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "typeKindedParams") (EVar "ps")) (EVar "ks"))))
(DFunDef false "typeKindedParams" ((PVar "ps") (PList)) (EVar "ps"))
(DFunDef false "typeKindedParams" ((PList) PWild) (EListLit))
(DTypeSig false "appliedHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "appliedHead" ((PVar "name") (PVar "params")) (EApp (EApp (EVar "appliedHeadGo") (EApp (EApp (EVar "tyConUnresolved") (EVar "name")) (EVar "None"))) (EVar "params")))
(DTypeSig false "appliedHeadGo" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "appliedHeadGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "appliedHeadGo" ((PVar "acc") (PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EVar "appliedHeadGo") (EApp (EApp (EVar "TyApp") (EVar "acc")) (EApp (EVar "TyVar") (EVar "p")))) (EVar "ps")))
(DTypeSig false "paramRequires" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Require")))))
(DFunDef false "paramRequires" ((PVar "iface") (PVar "params")) (EApp (EApp (EVar "map") (EApp (EVar "paramReq") (EVar "iface"))) (EVar "params")))
(DTypeSig false "paramReq" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Require"))))
(DFunDef false "paramReq" ((PVar "iface") (PVar "p")) (EApp (EApp (EApp (EVar "requireUnresolved") (EVar "iface")) (EListLit (EApp (EVar "TyVar") (EVar "p")))) (EVar "None")))
(DTypeSig false "conArity" (TyFun (TyCon "Variant") (TyCon "Int")))
(DFunDef false "conArity" ((PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EVar "listLen") (EVar "tys")))
(DFunDef false "conArity" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EVar "listLen") (EVar "fs")))
(DTypeSig false "genVars" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "genVars" ((PVar "prefix") (PVar "n")) (EApp (EApp (EApp (EVar "genVarsGo") (EVar "prefix")) (ELit (LInt 0))) (EVar "n")))
(DTypeSig false "genVarsGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "genVarsGo" ((PVar "prefix") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EVar "prefix") (EApp (EVar "intToString") (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "conBindPat" (TyFun (TyCon "Variant") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Pat"))))
(DFunDef false "conBindPat" ((PCon "Variant" (PVar "cname") (PCon "ConPos" PWild)) (PVar "vars")) (EApp (EApp (EApp (EVar "PCon") (EVar "cname")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "genPVar")) (EVar "vars"))))
(DFunDef false "conBindPat" ((PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fs") PWild)) (PVar "vars")) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "cname")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "recPatFields") (EVar "fs")) (EVar "vars"))) (EVar "False")))
(DTypeSig false "recPatFields" (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RecPatField")))))
(DFunDef false "recPatFields" ((PList) PWild) (EListLit))
(DFunDef false "recPatFields" (PWild (PList)) (EListLit))
(DFunDef false "recPatFields" ((PCons (PCon "Field" (PVar "n") PWild) (PVar "fs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EVar "genPVar") (EVar "v")))) (EApp (EApp (EVar "recPatFields") (EVar "fs")) (EVar "vs"))))
(DTypeSig false "deriveShowData" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))))
(DFunDef false "deriveShowData" ((PVar "iface") (PVar "callName") (PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (EVar "iface")) (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (EVar "callName")) (EListLit (EApp (EVar "genPVar") (EVar "derX")))) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "derX"))) (EApp (EApp (EVar "map") (EApp (EVar "showArm") (EVar "callName"))) (EVar "variants")))))))
(DTypeSig false "showArm" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyCon "Arm"))))
(DFunDef false "showArm" ((PVar "callName") (PAs "v" (PCon "Variant" (PVar "cname") (PVar "payload")))) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EVar "vars"))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "showBody") (EVar "callName")) (EVar "cname")) (EVar "payload")) (EVar "vars"))))))
(DTypeSig false "showBody" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr"))))))
(DFunDef false "showBody" (PWild (PVar "cname") PWild (PList)) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "cname"))))
(DFunDef false "showBody" ((PVar "callName") (PVar "cname") (PCon "ConNamed" (PVar "fs") PWild) (PCons (PVar "v") (PVar "vs"))) (EApp (EVar "concatStrings") (EBinOp "::" (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EVar "cname") (ELit (LString " {"))))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "showNamedParts") (EVar "callName")) (ELit (LInt 0))) (EVar "fs")) (EBinOp "::" (EVar "v") (EVar "vs"))) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (ELit (LString " }")))))))))
(DFunDef false "showBody" ((PVar "callName") (PVar "cname") PWild (PCons (PVar "v") (PVar "vs"))) (EApp (EVar "concatStrings") (EBinOp "::" (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EVar "cname") (ELit (LString " "))))) (EApp (EApp (EApp (EVar "showFieldParts") (EVar "callName")) (ELit (LInt 0))) (EBinOp "::" (EVar "v") (EVar "vs"))))))
(DTypeSig false "showFieldParts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "showFieldParts" (PWild PWild (PList)) (EListLit))
(DFunDef false "showFieldParts" ((PVar "callName") (PVar "i") (PCons (PVar "v") (PVar "vs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "showFieldPart") (EVar "callName")) (EVar "i")) (EVar "v")) (EApp (EApp (EApp (EVar "showFieldParts") (EVar "callName")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "vs"))))
(DTypeSig false "showFieldPart" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "showFieldPart" ((PVar "callName") (PLit (LInt 0)) (PVar "v")) (EListLit (EApp (EApp (EVar "wrappedFieldCall") (EVar "callName")) (EVar "v"))))
(DFunDef false "showFieldPart" ((PVar "callName") PWild (PVar "v")) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (ELit (LString " ")))) (EApp (EApp (EVar "wrappedFieldCall") (EVar "callName")) (EVar "v"))))
(DTypeSig false "wrappedFieldCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expr"))))
(DFunDef false "wrappedFieldCall" ((PVar "callName") (PVar "v")) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EApp (EVar "fieldWrapName") (EVar "callName")))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "callName"))) (EApp (EVar "EVar") (EVar "v")))))
(DTypeSig false "fieldWrapName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fieldWrapName" ((PLit (LString "debug"))) (ELit (LString "derivedDebugWrap")))
(DFunDef false "fieldWrapName" (PWild) (ELit (LString "derivedDisplayWrap")))
(DTypeSig false "showNamedParts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))))
(DFunDef false "showNamedParts" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "showNamedParts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "showNamedParts" ((PVar "callName") (PVar "i") (PCons (PCon "Field" (PVar "fn") PWild) (PVar "fs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "showNamedPart") (EVar "callName")) (EVar "i")) (EVar "fn")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "showNamedParts") (EVar "callName")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "fs")) (EVar "vs"))))
(DTypeSig false "showNamedPart" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr")))))))
(DFunDef false "showNamedPart" ((PVar "callName") (PLit (LInt 0)) (PVar "fn") (PVar "v")) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " = "))))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "callName"))) (EApp (EVar "EVar") (EVar "v")))))
(DFunDef false "showNamedPart" ((PVar "callName") PWild (PVar "fn") (PVar "v")) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " = "))))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "callName"))) (EApp (EVar "EVar") (EVar "v")))))
(DTypeSig false "deriveEqData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveEqData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Eq"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EApp (EVar "binMethod") (ELit (LString "eq"))) (EVar "derX")) (EVar "derY")) (EApp (EApp (EVar "EMatch") (EApp (EVar "ETuple") (EListLit (EApp (EVar "EVar") (EVar "derX")) (EApp (EVar "EVar") (EVar "derY"))))) (EApp (EVar "eqArms") (EVar "variants")))))))
(DTypeSig false "eqArms" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "eqArms" ((PVar "variants")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "variants")) (ELit (LInt 1))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "eqSameConArm")) (EVar "variants")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "PTuple") (EListLit (EVar "PWild") (EVar "PWild")))) (EListLit)) (EApp (EVar "EVar") (ELit (LString "False")))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (EVar "eqSameConArm")) (EVar "variants")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "eqSameConArm" (TyFun (TyCon "Variant") (TyCon "Arm")))
(DFunDef false "eqSameConArm" ((PAs "v" (PCon "Variant" PWild PWild))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "conArity") (EVar "v"))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "PTuple") (EListLit (EApp (EApp (EVar "conBindPat") (EVar "v")) (EApp (EApp (EVar "genVars") (EVar "derA")) (EVar "n"))) (EApp (EApp (EVar "conBindPat") (EVar "v")) (EApp (EApp (EVar "genVars") (EVar "derB")) (EVar "n")))))) (EListLit)) (EApp (EApp (EApp (EVar "eqBody") (EVar "n")) (EApp (EApp (EVar "genVars") (EVar "derA")) (EVar "n"))) (EApp (EApp (EVar "genVars") (EVar "derB")) (EVar "n")))))))
(DTypeSig false "eqBody" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr")))))
(DFunDef false "eqBody" ((PLit (LInt 0)) PWild PWild) (EApp (EVar "EVar") (ELit (LString "True"))))
(DFunDef false "eqBody" (PWild (PVar "avars") (PVar "bvars")) (EApp (EVar "andAll") (EApp (EApp (EVar "zipEqCalls") (EVar "avars")) (EVar "bvars"))))
(DTypeSig false "zipEqCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "zipEqCalls" ((PList) PWild) (EListLit))
(DFunDef false "zipEqCalls" (PWild (PList)) (EListLit))
(DFunDef false "zipEqCalls" ((PCons (PVar "a") (PVar "arest")) (PCons (PVar "b") (PVar "brest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "eq"))) (EApp (EVar "EVar") (EVar "a"))) (EApp (EVar "EVar") (EVar "b"))) (EApp (EApp (EVar "zipEqCalls") (EVar "arest")) (EVar "brest"))))
(DTypeSig false "andAll" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "andAll" ((PList)) (EApp (EVar "EVar") (ELit (LString "True"))))
(DFunDef false "andAll" ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "andLeft") (EVar "first")) (EVar "rest")))
(DTypeSig false "andLeft" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "andLeft" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "andLeft" ((PVar "acc") (PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "andLeft") (EApp (EApp (EApp (EVar "binOp") (ELit (LString "&&"))) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "deriveOrdData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveOrdData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Ord"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EApp (EVar "binMethod") (ELit (LString "compare"))) (EVar "derX")) (EVar "derY")) (EApp (EApp (EVar "EMatch") (EApp (EVar "ETuple") (EListLit (EApp (EVar "EVar") (EVar "derX")) (EApp (EVar "EVar") (EVar "derY"))))) (EApp (EVar "ordArms") (EVar "variants")))))))
(DTypeSig false "ordArms" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "ordArms" ((PVar "variants")) (EBlock (DoLet false false (PVar "indexed") (EApp (EApp (EVar "indexFrom") (ELit (LInt 0))) (EVar "variants"))) (DoExpr (EIf (EBinOp "<=" (EApp (EVar "listLen") (EVar "variants")) (EVar "ordPairLimit")) (EApp (EApp (EVar "flatMap") (EApp (EVar "ordRow") (EVar "indexed"))) (EVar "indexed")) (EBlock (DoLet false false (PVar "withFields") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "v"))) (EBinOp ">" (EApp (EVar "conArity") (EVar "v")) (ELit (LInt 0))))) (EVar "indexed"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "v"))) (EApp (EApp (EApp (EVar "ordCell") (EVar "i")) (EVar "v")) (ETuple (EVar "i") (EVar "v"))))) (EVar "withFields")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "ordByPlace") (EVar "indexed")))))))))))
(DTypeSig false "ordPairLimit" (TyCon "Int"))
(DFunDef false "ordPairLimit" () (ELit (LInt 20)))
(DTypeSig false "ordByPlace" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Variant"))) (TyCon "Expr")))
(DFunDef false "ordByPlace" ((PVar "indexed")) (EBlock (DoLet false false (PVar "place") (ELam ((PVar "subject")) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "subject"))) (EApp (EApp (EVar "map") (EVar "placeArm")) (EVar "indexed"))))) (DoExpr (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "compare"))) (EApp (EApp (EVar "EAnnot") (EApp (EVar "place") (EVar "derX"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None")))) (EApp (EVar "place") (EVar "derY"))))))
(DTypeSig false "placeArm" (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyCon "Arm")))
(DFunDef false "placeArm" ((PTuple (PVar "i") (PVar "v"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v"))))) (EListLit)) (EApp (EVar "intLit") (EVar "i"))))
(DTypeSig false "indexFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "a"))))))
(DFunDef false "indexFrom" (PWild (PList)) (EListLit))
(DFunDef false "indexFrom" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EApp (EApp (EVar "indexFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "xs"))))
(DTypeSig false "ordRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Variant"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "ordRow" ((PVar "indexed") (PTuple (PVar "i") (PVar "vi"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ordCell") (EVar "i")) (EVar "vi"))) (EVar "indexed")))
(DTypeSig false "ordCell" (TyFun (TyCon "Int") (TyFun (TyCon "Variant") (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyCon "Arm")))))
(DFunDef false "ordCell" ((PVar "i") (PVar "vi") (PTuple (PVar "j") (PVar "vj"))) (EBlock (DoLet false false (PVar "avars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "vi")))) (DoLet false false (PVar "bvars") (EApp (EApp (EVar "genVars") (EVar "derB")) (EApp (EVar "conArity") (EVar "vj")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "PTuple") (EListLit (EApp (EApp (EVar "conBindPat") (EVar "vi")) (EVar "avars")) (EApp (EApp (EVar "conBindPat") (EVar "vj")) (EVar "bvars"))))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "ordBody") (EVar "i")) (EVar "j")) (EVar "avars")) (EVar "bvars"))))))
(DTypeSig false "ordBody" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr"))))))
(DFunDef false "ordBody" ((PVar "i") (PVar "j") (PVar "avars") (PVar "bvars")) (EIf (EBinOp "<" (EVar "i") (EVar "j")) (EApp (EVar "EVar") (ELit (LString "Lt"))) (EIf (EBinOp ">" (EVar "i") (EVar "j")) (EApp (EVar "EVar") (ELit (LString "Gt"))) (EIf (EVar "otherwise") (EApp (EVar "lexCompareExprs") (EApp (EApp (EVar "zipExprPairs") (EVar "avars")) (EVar "bvars"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "zipExprPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "zipExprPairs" ((PList) PWild) (EListLit))
(DFunDef false "zipExprPairs" (PWild (PList)) (EListLit))
(DFunDef false "zipExprPairs" ((PCons (PVar "a") (PVar "arest")) (PCons (PVar "b") (PVar "brest"))) (EBinOp "::" (ETuple (EApp (EVar "EVar") (EVar "a")) (EApp (EVar "EVar") (EVar "b"))) (EApp (EApp (EVar "zipExprPairs") (EVar "arest")) (EVar "brest"))))
(DTypeSig false "lexCompareExprs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyCon "Expr")))
(DFunDef false "lexCompareExprs" ((PList)) (EApp (EVar "EVar") (ELit (LString "Eq"))))
(DFunDef false "lexCompareExprs" ((PList (PTuple (PVar "ea") (PVar "eb")))) (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "compare"))) (EVar "ea")) (EVar "eb")))
(DFunDef false "lexCompareExprs" ((PCons (PTuple (PVar "ea") (PVar "eb")) (PVar "rest"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "compare"))) (EVar "ea")) (EVar "eb"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EApp (EVar "PCon") (ELit (LString "Eq"))) (EVar "OriginUnresolved")) (EListLit))) (EListLit)) (EApp (EVar "lexCompareExprs") (EVar "rest"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "genPVar") (EVar "derC"))) (EListLit)) (EApp (EVar "EVar") (EVar "derC"))))))
(DTypeSig false "deriveHashData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveHashData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Hashable"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (ELit (LString "hash"))) (EListLit (EApp (EVar "genPVar") (EVar "derX")))) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "derX"))) (EApp (EApp (EVar "map") (EVar "hashArm")) (EApp (EApp (EVar "indexFrom") (ELit (LInt 0))) (EVar "variants"))))))))
(DTypeSig false "hashArm" (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyCon "Arm")))
(DFunDef false "hashArm" ((PTuple (PVar "i") (PVar "v"))) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EVar "vars"))) (EListLit)) (EApp (EApp (EVar "hashFold") (EApp (EVar "intLit") (EVar "i"))) (EVar "vars"))))))
(DTypeSig false "hashFold" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr"))))
(DFunDef false "hashFold" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "hashFold" ((PVar "acc") (PCons (PVar "v") (PVar "vs"))) (EApp (EApp (EVar "hashFold") (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "derivedHashStep")))) (EVar "acc"))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "hash")))) (EApp (EVar "EVar") (EVar "v"))))) (EVar "vs")))
(DTypeSig false "deriveGenericData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveGenericData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Generic"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (ELit (LString "toRep"))) (EListLit (EApp (EVar "genPVar") (EVar "derX")))) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "derX"))) (EApp (EApp (EVar "map") (EVar "genericArm")) (EVar "variants")))))))
(DTypeSig false "genericArm" (TyFun (TyCon "Variant") (TyCon "Arm")))
(DFunDef false "genericArm" ((PAs "v" (PCon "Variant" (PVar "cname") (PVar "payload")))) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EVar "vars"))) (EListLit)) (EApp (EApp (EApp (EVar "genericRep") (EVar "cname")) (EVar "payload")) (EVar "vars"))))))
(DTypeSig false "genericRep" (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr")))))
(DFunDef false "genericRep" ((PVar "cname") (PCon "ConNamed" (PVar "fs") PWild) (PVar "vars")) (EApp (EApp (EApp (EVar "callBin") (ELit (LString "RRecord"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "cname")))) (EApp (EVar "EListLit") (EApp (EApp (EVar "genericRFields") (EVar "fs")) (EVar "vars")))))
(DFunDef false "genericRep" ((PVar "cname") PWild (PVar "vars")) (EApp (EApp (EApp (EVar "callBin") (ELit (LString "RCon"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "cname")))) (EApp (EVar "EListLit") (EApp (EApp (EVar "map") (EVar "repOf")) (EVar "vars")))))
(DTypeSig false "genericRFields" (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "genericRFields" ((PList) PWild) (EListLit))
(DFunDef false "genericRFields" (PWild (PList)) (EListLit))
(DFunDef false "genericRFields" ((PCons (PCon "Field" (PVar "fn") PWild) (PVar "fs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "ERecordCreate") (ELit (LString "RField"))) (EVar "OriginUnresolved")) (EListLit (EApp (EApp (EVar "FieldAssign") (ELit (LString "fieldName"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "fn")))) (EApp (EApp (EVar "FieldAssign") (ELit (LString "fieldRep"))) (EApp (EVar "repOf") (EVar "v"))))) (EApp (EApp (EVar "genericRFields") (EVar "fs")) (EVar "vs"))))
(DTypeSig false "repOf" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "repOf" ((PVar "x")) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "toRep")))) (EApp (EVar "EVar") (EVar "x"))))
(DTypeSig false "mergeIfaceDefaults" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "mergeIfaceDefaults" ((PVar "prog")) (EApp (EApp (EVar "map") (EVar "mergeIfaceDecl")) (EVar "prog")))
(DTypeSig false "mergeIfaceDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "mergeIfaceDecl" ((PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EVar "mergeIfaceMethods") (EVar "methods"))))))
(DFunDef false "mergeIfaceDecl" ((PAs "d" (POr (PCon "DAttrib" PWild PWild) (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "mergeIfaceMethods" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "mergeIfaceMethods" ((PVar "methods")) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "fold") (EVar "insertMethod")) (ERecordCreate "MergedMethods" ((fa "byName" (EVar "omEmpty")) (fa "order" (EListLit)) (fa "lastDefault" (ELit (LString ""))) (fa "apart" (EListLit))))) (EVar "methods"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "methodAt") (EFieldAccess (EVar "merged") "byName"))) (EApp (EVar "reverseL") (EFieldAccess (EVar "merged") "order"))) (EApp (EVar "reverseL") (EFieldAccess (EVar "merged") "apart"))))))
(DData Private "MergedMethods" () ((variant "MergedMethods" (ConNamed (field "byName" (TyApp (TyCon "OrdMap") (TyCon "IfaceMethod"))) (field "order" (TyApp (TyCon "List") (TyCon "String"))) (field "lastDefault" (TyCon "String")) (field "apart" (TyApp (TyCon "List") (TyCon "IfaceMethod")))))) ())
(DTypeSig false "methodAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "IfaceMethod")) (TyFun (TyCon "String") (TyCon "IfaceMethod"))))
(DFunDef false "methodAt" ((PVar "byName") (PVar "n")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "mergeIfaceMethods: unreachable — name inserted but missing"))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))
(DTypeSig false "insertMethod" (TyFun (TyCon "MergedMethods") (TyFun (TyCon "IfaceMethod") (TyCon "MergedMethods"))))
(DFunDef false "insertMethod" ((PVar "acc") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "methodName") (EVar "m"))) (DoLet false false (PVar "last") (EIf (EApp (EVar "hasDefault") (EVar "m")) (EVar "name") (EFieldAccess (EVar "acc") "lastDefault"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "acc") "byName")) (arm (PCon "None") () (ERecordUpdate (EVar "acc") ((fa "byName" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "m")) (EFieldAccess (EVar "acc") "byName"))) (fa "order" (EBinOp "::" (EVar "name") (EFieldAccess (EVar "acc") "order"))) (fa "lastDefault" (EVar "last"))))) (arm (PCon "Some" (PVar "prev")) ((GBool (EBinOp "&&" (EApp (EVar "hasSignature") (EVar "prev")) (EApp (EVar "hasSignature") (EVar "m"))))) (ERecordUpdate (EVar "acc") ((fa "apart" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "acc") "apart"))) (fa "lastDefault" (EVar "last"))))) (arm (PCon "Some" (PVar "prev")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "hasDefault") (EVar "prev")) (EApp (EVar "hasDefault") (EVar "m"))) (EBinOp "/=" (EFieldAccess (EVar "acc") "lastDefault") (EVar "name"))))) (ERecordUpdate (EVar "acc") ((fa "apart" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "acc") "apart"))) (fa "lastDefault" (EVar "last"))))) (arm (PCon "Some" (PVar "prev")) () (ERecordUpdate (EVar "acc") ((fa "byName" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "mergeTwo") (EVar "prev")) (EVar "m"))) (EFieldAccess (EVar "acc") "byName"))) (fa "lastDefault" (EVar "last")))))))))
(DTypeSig false "hasDefault" (TyFun (TyCon "IfaceMethod") (TyCon "Bool")))
(DFunDef false "hasDefault" ((PCon "IfaceMethod" PWild PWild (PVar "def") PWild)) (EApp (EVar "isSome") (EVar "def")))
(DTypeSig false "hasSignature" (TyFun (TyCon "IfaceMethod") (TyCon "Bool")))
(DFunDef false "hasSignature" ((PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild)) (EVar "False"))
(DFunDef false "hasSignature" (PWild) (EVar "True"))
(DTypeSig false "mergeTwo" (TyFun (TyCon "IfaceMethod") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "mergeTwo" ((PCon "IfaceMethod" (PVar "n") (PVar "prevTy") (PVar "prevDef") (PVar "prevLoc")) (PCon "IfaceMethod" PWild (PVar "mTy") (PVar "mDef") (PVar "mLoc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EApp (EApp (EVar "mergedType") (EVar "prevTy")) (EVar "mTy"))) (EApp (EApp (EVar "mergedDefault") (EVar "prevDef")) (EVar "mDef"))) (EApp (EApp (EVar "mergedLoc") (EVar "prevLoc")) (EVar "mLoc"))))
(DTypeSig false "mergedType" (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mergedType" ((PCon "TyVar" (PLit (LString "_"))) (PVar "mTy")) (EVar "mTy"))
(DFunDef false "mergedType" ((PVar "prevTy") PWild) (EVar "prevTy"))
(DTypeSig false "mergedDefault" (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyApp (TyCon "Option") (TyCon "MethodDefault")))))
(DFunDef false "mergedDefault" ((PCon "Some" (PCon "MethodDefault" (PVar "prev"))) (PCon "Some" (PCon "MethodDefault" (PVar "more")))) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EBinOp "++" (EVar "prev") (EVar "more")))))
(DFunDef false "mergedDefault" ((PCon "Some" (PVar "d")) (PCon "None")) (EApp (EVar "Some") (EVar "d")))
(DFunDef false "mergedDefault" ((PCon "None") (PVar "mDef")) (EVar "mDef"))
(DTypeSig false "mergedLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "mergedLoc" ((PCon "Some" (PVar "l")) PWild) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mergedLoc" ((PCon "None") (PVar "mLoc")) (EVar "mLoc"))
(DTypeSig false "methodName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "methodName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "concatMapDecl" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "concatMapDecl" ((PVar "f") (PVar "prog")) (EApp (EVar "concatLists") (EApp (EApp (EVar "map") (EVar "f")) (EVar "prog"))))
(DTypeSig false "concatLists" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "concatLists" ((PList)) (EListLit))
(DFunDef false "concatLists" ((PCons (PVar "xs") (PVar "rest"))) (EBinOp "++" (EVar "xs") (EApp (EVar "concatLists") (EVar "rest"))))
(DTypeSig true "collectRecordNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectRecordNames" ((PList)) (EListLit))
(DFunDef false "collectRecordNames" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "variants"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EVar "conNamedCtorNames") (EVar "variants")) (EApp (EVar "collectRecordNames") (EVar "rest"))))
(DFunDef false "collectRecordNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "collectRecordNames") (EVar "rest")))
(DTypeSig false "conNamedCtorNames" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "conNamedCtorNames" ((PList)) (EListLit))
(DFunDef false "conNamedCtorNames" ((PCons (PCon "Variant" (PVar "n") (PCon "ConNamed" PWild PWild)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "conNamedCtorNames") (EVar "rest"))))
(DFunDef false "conNamedCtorNames" ((PCons (PCon "Variant" PWild (PCon "ConPos" PWild)) (PVar "rest"))) (EApp (EVar "conNamedCtorNames") (EVar "rest")))
(DTypeSig false "rewriteRecordPun" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "rewriteRecordPun" ((PVar "recordNames") (PCon "ESetLit" (PVar "name") (PVar "items"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "recordNames")) (EBinOp ">" (EApp (EVar "listLen") (EVar "items")) (ELit (LInt 0)))) (EApp (EApp (EVar "allList") (EVar "isVarExpr")) (EVar "items"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "name")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "punField")) (EVar "items"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rewriteRecordPun" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isVarExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isVarExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isVarExpr") (EVar "e")))
(DFunDef false "isVarExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isVarExpr") (EVar "e")))
(DFunDef false "isVarExpr" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "isVarExpr" (PWild) (EVar "False"))
(DTypeSig false "punField" (TyFun (TyCon "Expr") (TyCon "FieldAssign")))
(DFunDef false "punField" ((PVar "e")) (EMatch (EApp (EVar "punName") (EVar "e")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "FieldAssign") (ELit (LString ""))) (EApp (EVar "EVar") (ELit (LString "")))))))
(DTypeSig false "punName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "punName" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "punName") (EVar "e")))
(DFunDef false "punName" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "punName") (EVar "e")))
(DFunDef false "punName" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "punName" (PWild) (EVar "None"))
(DTypeSig true "punImportedRecords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "punImportedRecords" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "punImportedRecords" ((PVar "records") (PVar "prog")) (ELetGroup ((lgb "go" (clause ((PVar "e")) (EMatch (EApp (EApp (EVar "punOfLoweredSet") (EVar "records")) (EVar "e")) (arm (PCon "Some" (PVar "pun")) () (EVar "pun")) (arm (PCon "None") () (EApp (EApp (EVar "mapChildExprs") (EVar "go")) (EVar "e"))))))) (EApp (EApp (EVar "map") (EApp (EVar "mapDeclBodies") (EVar "go"))) (EVar "prog"))))
(DTypeSig false "punOfLoweredSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "punOfLoweredSet" ((PVar "records") (PCon "EHeadAnnot" (PCon "EApp" (PCon "EVar" (PVar "f")) (PCon "EListLit" (PVar "items"))) (PCon "TyApp" (PRec "TyCon" ((rf "tyConName" (PVar "name"))) false) (PCon "TyVar" (PLit (LString "_a")))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EApp (EVar "preludeQualified") (ELit (LString "fromEntries")))) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "records"))) (EBinOp ">" (EApp (EVar "listLen") (EVar "items")) (ELit (LInt 0)))) (EApp (EApp (EVar "allList") (EVar "isVarExpr")) (EVar "items"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "name")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "punField")) (EVar "items")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "punOfLoweredSet" (PWild PWild) (EVar "None"))
(DTypeSig false "lowerLiteralsAndDo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "lowerLiteralsAndDo" ((PVar "records")) (ELetGroup ((lgb "go" (clause ((PVar "e")) (EApp (EVar "rewriteDo") (EApp (EVar "lowerContainerLiterals") (EApp (EApp (EVar "mapChildExprs") (EVar "go")) (EApp (EApp (EVar "rewriteRecordPun") (EVar "records")) (EVar "e")))))))) (EVar "go")))
(DTypeSig false "lowerContainerLiterals" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "lowerContainerLiterals" ((PCon "EMapLit" (PVar "name") (PVar "kvs"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "fromEntries")))) (EApp (EVar "EListLit") (EApp (EApp (EVar "map") (EVar "kvToTuple")) (EVar "kvs"))))) (EApp (EApp (EVar "pinType") (EVar "name")) (EListLit (EApp (EVar "TyVar") (ELit (LString "_k"))) (EApp (EVar "TyVar") (ELit (LString "_v")))))))
(DFunDef false "lowerContainerLiterals" ((PCon "ESetLit" (PVar "name") (PVar "items"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "fromEntries")))) (EApp (EVar "EListLit") (EVar "items")))) (EApp (EApp (EVar "pinType") (EVar "name")) (EListLit (EApp (EVar "TyVar") (ELit (LString "_a")))))))
(DFunDef false "lowerContainerLiterals" ((PVar "e")) (EVar "e"))
(DTypeSig false "kvToTuple" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "kvToTuple" ((PTuple (PVar "k") (PVar "v"))) (EBlock (DoLet false false (PVar "pair") (EApp (EVar "ETuple") (EListLit (EVar "k") (EVar "v")))) (DoExpr (EApp (EApp (EVar "locatedAt") (EApp (EVar "exprSpanLoc") (EVar "pair"))) (EVar "pair")))))
(DTypeSig false "pinType" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "pinType" ((PVar "name") (PVar "args")) (EApp (EApp (EVar "pinTypeGo") (EApp (EApp (EVar "tyConUnresolved") (EVar "name")) (EVar "None"))) (EVar "args")))
(DTypeSig false "pinTypeGo" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "pinTypeGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "pinTypeGo" ((PVar "acc") (PCons (PVar "t") (PVar "ts"))) (EApp (EApp (EVar "pinTypeGo") (EApp (EApp (EVar "TyApp") (EVar "acc")) (EVar "t"))) (EVar "ts")))
(DTypeSig true "moduleAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleAliases" ((PList)) (EListLit))
(DFunDef false "moduleAliases" ((PCons (PCon "DUse" PWild (PCon "UseAlias" PWild (PVar "a")) PWild) (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "moduleAliases") (EVar "rest"))))
(DFunDef false "moduleAliases" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "moduleAliases") (EListLit (EVar "d"))) (EApp (EVar "moduleAliases") (EVar "rest"))))
(DFunDef false "moduleAliases" ((PCons PWild (PVar "rest"))) (EApp (EVar "moduleAliases") (EVar "rest")))
(DTypeSig true "qualifyAliasRefsWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "qualifyAliasRefsWith" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "qualifyAliasRefsWith" ((PVar "aliases") (PVar "prog")) (EApp (EApp (EVar "mapProg") (EApp (EVar "rewriteAliasQual") (EVar "aliases"))) (EVar "prog")))
(DTypeSig false "qualifyAliasRefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "qualifyAliasRefs" ((PVar "prog")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "bindUsedQualifiers") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "qualifyAliasRefsWith") (EApp (EVar "moduleAliases") (EVar "bound"))) (EVar "bound")))))
(DTypeSig false "rewriteAliasQual" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "rewriteAliasQual" ((PVar "aliases") (PAs "e" (PCon "EFieldAccess" (PVar "head") (PVar "f") PWild))) (EMatch (EApp (EVar "stripLocE") (EVar "head")) (arm (PCon "EVar" (PVar "a")) () (EIf (EApp (EApp (EVar "contains") (EVar "a")) (EVar "aliases")) (EApp (EApp (EApp (EVar "qualifiedAt") (EVar "head")) (EVar "f")) (EApp (EVar "EVar") (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "f")))) (EVar "e"))) (arm PWild () (EVar "e"))))
(DFunDef false "rewriteAliasQual" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "qualifiedAt" (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "qualifiedAt" ((PCon "ELoc" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) PWild) (PVar "member") (PVar "e")) (EApp (EApp (EVar "ELoc") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EBinOp "+" (EBinOp "+" (EVar "ec") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "member"))))) (EVar "e")))
(DFunDef false "qualifiedAt" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig true "desugar" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "desugar" ((PVar "prog")) (EApp (EApp (EApp (EVar "desugarStamped") (ELit (LString ""))) (ELit (LString ""))) (EVar "prog")))
(DTypeSig true "desugarPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "desugarPrelude" ((PVar "prog")) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "preludeModuleId")) (ELit (LString ""))) (EVar "prog")))
(DTypeSig true "desugarIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "desugarIn" ((PVar "mid") (PVar "prog")) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (EVar "mid")) (EVar "prog")))
(DTypeSig true "desugarStamped" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugarStamped" ((PVar "mid") (PVar "stamp") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "desugar")))) (DoLet false false (PVar "expanded") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "map") (EVar "unwrapAttributes")) (EVar "prog")) (EVar "qualifyAliasRefs")) (EVar "mergeIfaceDefaults")) (EApp (EVar "concatMapDecl") (EVar "expandDecl")))) (DoLet false false (PVar "literals") (EApp (EVar "lowerLiteralsAndDo") (EApp (EVar "collectRecordNames") (EVar "expanded")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "map") (EApp (EVar "mapDeclBodies") (EVar "literals"))) (EVar "expanded")) (EApp (EVar "map") (EApp (EVar "mapDeclBodies") (EVar "lowerSugar")))) (EApp (EVar "scopePreludeRefs") (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")))) (EApp (EVar "stampBinderIds") (EVar "stamp"))) (EApp (EVar "map") (EVar "renameSentinelExtern"))))))
(DTypeSig false "unwrapAttributes" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "unwrapAttributes" ((PAs "d" (PCon "DAttrib" PWild PWild))) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "bareDecl") (EVar "d"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "isNoInline")) (EApp (EVar "declAttrs") (EVar "d"))) (EApp (EVar "isFunctionDecl") (EVar "bare"))) (EApp (EApp (EVar "DAttrib") (EListLit (EVar "AttrNoInline"))) (EVar "bare")) (EVar "bare")))))
(DFunDef false "unwrapAttributes" ((PVar "d")) (EVar "d"))
(DTypeSig false "isNoInline" (TyFun (TyCon "Attr") (TyCon "Bool")))
(DFunDef false "isNoInline" ((PCon "AttrNoInline")) (EVar "True"))
(DFunDef false "isNoInline" (PWild) (EVar "False"))
(DTypeSig false "isFunctionDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isFunctionDecl" ((PCon "DTypeSig" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isFunctionDecl" ((PCon "DFunDef" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isFunctionDecl" (PWild) (EVar "False"))
(DTypeSig false "renameSentinelExtern" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "renameSentinelExtern" ((PCon "DExtern" (PVar "d"))) (EApp (EVar "DExtern") (ERecordUpdate (EVar "d") ((fa "edName" (EApp (EVar "sentinelExternName") (EFieldAccess (EVar "d") "edName")))))))
(DFunDef false "renameSentinelExtern" ((PVar "d")) (EVar "d"))
(DTypeSig false "scopePreludeRefs" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "scopePreludeRefs" ((PCon "True") (PVar "prog")) (EApp (EApp (EVar "mapProg") (EVar "barePreludeRef")) (EVar "prog")))
(DFunDef false "scopePreludeRefs" ((PCon "False") (PVar "prog")) (EIf (EApp (EApp (EVar "any") (EVar "declHasPreludeRef")) (EVar "prog")) (EBinOp "::" (EVar "preludeAliasDecl") (EVar "prog")) (EVar "prog")))
(DTypeSig false "preludeAliasDecl" (TyCon "Decl"))
(DFunDef false "preludeAliasDecl" () (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseAlias") (EListLit (ELit (LString "core")))) (EVar "preludeAlias"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<desugar:core>"))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1)))))
(DTypeSig false "barePreludeRef" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "barePreludeRef" ((PAs "e" (PCon "EVar" (PVar "n")))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "preludePrefix")) (EVar "n")) (arm (PCon "Some" (PVar "bare")) () (EApp (EVar "EVar") (EVar "bare"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "barePreludeRef" ((PVar "e")) (EVar "e"))
(DTypeSig false "declHasPreludeRef" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declHasPreludeRef" ((PVar "d")) (EApp (EApp (EVar "any") (ELam ((PCon "DeclBody" PWild (PVar "e"))) (EApp (EVar "hasPreludeRef") (EVar "e")))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "hasPreludeRef" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hasPreludeRef" ((PCon "EVar" (PVar "n"))) (EApp (EApp (EVar "startsWith") (EVar "preludePrefix")) (EVar "n")))
(DFunDef false "hasPreludeRef" ((PVar "e")) (EApp (EApp (EVar "any") (EVar "hasPreludeRef")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "preludePrefix" (TyCon "String"))
(DFunDef false "preludePrefix" () (EApp (EVar "preludeQualified") (ELit (LString ""))))
(DTypeSig false "binderOrdinalRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "binderOrdinalRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "freshBinderId" (TyFun (TyCon "String") (TyCon "BinderId")))
(DFunDef false "freshBinderId" ((PVar "mid")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "binderOrdinalRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binderOrdinalRef")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "BinderId") (EVar "mid")) (EVar "n")))))
(DTypeSig true "reserveBinderOrdinals" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "reserveBinderOrdinals" ((PVar "n")) (EBlock (DoLet false false (PVar "first") (EUnOp "!" (EVar "binderOrdinalRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binderOrdinalRef")) (EBinOp "+" (EVar "first") (EVar "n")))) (DoExpr (EVar "first"))))
(DTypeSig false "stampBinderIds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "stampBinderIds" ((PVar "mid") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EVar "stampDecl") (EVar "mid"))) (EVar "prog")))
(DTypeSig false "stampDecl" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "e"))) (EVar "site")) (EApp (EVar "freshBinderId") (EVar "mid"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EApp (EVar "map") (EApp (EVar "stampLetBind") (EVar "mid"))) (EVar "binds"))))
(DFunDef false "stampDecl" ((PVar "mid") (PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "stampIfaceMethod") (EVar "mid"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "mid") (PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "stampImplMethod") (EVar "mid"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "stampPropParam") (EVar "mid"))) (EVar "params"))) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDecl") (EVar "mid")) (EVar "d"))))
(DFunDef false "stampDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "stampPropParam" (TyFun (TyCon "String") (TyFun (TyCon "PropParam") (TyCon "PropParam"))))
(DFunDef false "stampPropParam" ((PVar "mid") (PCon "PropParam" (PVar "x") (PVar "l") PWild (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "PropParam") (EVar "x")) (EVar "l")) (EApp (EVar "freshBinderId") (EVar "mid"))) (EVar "ty")))
(DTypeSig false "stampIfaceMethod" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "stampIfaceMethod" (PWild (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "stampIfaceMethod" ((PVar "mid") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "cs"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EVar "map") (EApp (EVar "stampFunClause") (EVar "mid"))) (EVar "cs"))))) (EVar "mloc")))
(DTypeSig false "stampImplMethod" (TyFun (TyCon "String") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod"))))
(DFunDef false "stampImplMethod" ((PVar "mid") (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "e"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "e"))))
(DTypeSig false "stampExpr" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampExpr" ((PVar "mid") (PVar "e")) (EApp (EApp (EVar "mapExpr") (EApp (EVar "stampNode") (EVar "mid"))) (EVar "e")))
(DTypeSig false "stampNode" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "ELam" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "ELam") (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EVar "b")))
(DFunDef false "stampNode" ((PVar "mid") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e1")) (EVar "e2")))
(DFunDef false "stampNode" ((PVar "mid") (PCon "ELetGroup" (PVar "bs") (PVar "e2"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EVar "map") (EApp (EVar "stampLetBindHead") (EVar "mid"))) (EVar "bs"))) (EVar "e2")))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EVar "e0")) (EApp (EApp (EVar "map") (EApp (EVar "stampArm") (EVar "mid"))) (EVar "arms"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EVar "map") (EApp (EVar "stampGuardArm") (EVar "mid"))) (EVar "arms"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EVar "map") (EApp (EVar "stampStmt") (EVar "mid"))) (EVar "stmts"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EVar "map") (EApp (EVar "stampStmt") (EVar "mid"))) (EVar "stmts"))))
(DFunDef false "stampNode" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "stampLetBind" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampLetBind" ((PVar "mid") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild)) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "stampFunClause") (EVar "mid"))) (EVar "clauses"))) (EVar "site")) (EApp (EVar "freshBinderId") (EVar "mid"))))
(DTypeSig false "stampFunClause" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "stampFunClause" ((PVar "mid") (PCon "FunClause" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "FunClause") (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "b"))))
(DTypeSig false "stampLetBindHead" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampLetBindHead" ((PVar "mid") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild)) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "b")) () (EApp (EApp (EVar "FunClause") (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EVar "b")))))) (EVar "clauses"))) (EVar "site")) (EApp (EVar "freshBinderId") (EVar "mid"))))
(DTypeSig false "stampArm" (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyCon "Arm"))))
(DFunDef false "stampArm" ((PVar "mid") (PCon "Arm" (PVar "p") (PVar "gs") (PVar "b"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EApp (EApp (EVar "map") (EApp (EVar "stampGuard") (EVar "mid"))) (EVar "gs"))) (EVar "b")))
(DTypeSig false "stampGuardArm" (TyFun (TyCon "String") (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))
(DFunDef false "stampGuardArm" ((PVar "mid") (PCon "GuardArm" (PVar "gs") (PVar "b"))) (EApp (EApp (EVar "GuardArm") (EApp (EApp (EVar "map") (EApp (EVar "stampGuard") (EVar "mid"))) (EVar "gs"))) (EVar "b")))
(DTypeSig false "stampGuard" (TyFun (TyCon "String") (TyFun (TyCon "Guard") (TyCon "Guard"))))
(DFunDef false "stampGuard" ((PVar "mid") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e")))
(DFunDef false "stampGuard" (PWild (PVar "g")) (EVar "g"))
(DTypeSig false "stampStmt" (TyFun (TyCon "String") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "stampStmt" ((PVar "mid") (PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "DoBind") (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e")))
(DFunDef false "stampStmt" ((PVar "mid") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e")) (EVar "site")))
(DFunDef false "stampStmt" (PWild (PVar "s")) (EVar "s"))
(DTypeSig false "stampPat" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "stampPat" ((PVar "mid") (PVar "p")) (EApp (EApp (EVar "stampPatBy") (ELam (PWild) (EApp (EVar "freshBinderId") (EVar "mid")))) (EVar "p")))
(DTypeSig false "stampPatBy" (TyFun (TyFun (TyCon "String") (TyCon "BinderId")) (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PVar" (PVar "x") (PVar "l") PWild)) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EApp (EVar "mint") (EVar "x"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EApp (EVar "mint") (EVar "x"))) (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "stampPatBy") (EVar "mint"))) (EVar "ps"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "h"))) (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "t"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EApp (EVar "stampPatBy") (EVar "mint"))) (EVar "ps"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EApp (EVar "stampPatBy") (EVar "mint"))) (EVar "ps"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PRec" (PVar "n") (PVar "org") (PVar "fields") (PVar "isOpen"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "stampRecFieldBy") (EVar "mint"))) (EVar "fields"))) (EVar "isOpen")))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "POr" (PCons (PVar "p") (PVar "ps")))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))) (DoLet false false (PVar "shared") (EApp (EVar "patBinderIds") (EVar "first"))) (DoExpr (EApp (EVar "POr") (EBinOp "::" (EVar "first") (EApp (EApp (EVar "map") (EApp (EVar "stampPatBy") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "sharedBinderId") (EVar "mint")) (EVar "shared")) (EVar "x"))))) (EVar "ps")))))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PLoc" (PVar "l") (PVar "p"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))) (EVar "t")))
(DFunDef false "stampPatBy" (PWild (PAs "p" (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList))))) (EVar "p"))
(DTypeSig false "sharedBinderId" (TyFun (TyFun (TyCon "String") (TyCon "BinderId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "sharedBinderId" ((PVar "mint") (PVar "shared") (PVar "x")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "x")) (EVar "shared")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EApp (EVar "mint") (EVar "x")))))
(DTypeSig false "patBinderIds" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "patBinderIds" ((PCon "PVar" (PVar "x") PWild (PVar "b"))) (EListLit (ETuple (EVar "x") (EVar "b"))))
(DFunDef false "patBinderIds" ((PCon "PAs" (PVar "x") PWild (PVar "b") (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EVar "b")) (EApp (EVar "patBinderIds") (EVar "p"))))
(DFunDef false "patBinderIds" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patBinderIds")) (EVar "ps")))
(DFunDef false "patBinderIds" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EVar "patBinderIds") (EVar "h")) (EApp (EVar "patBinderIds") (EVar "t"))))
(DFunDef false "patBinderIds" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patBinderIds")) (EVar "ps")))
(DFunDef false "patBinderIds" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patBinderIds")) (EVar "ps")))
(DFunDef false "patBinderIds" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EVar "recFieldBinderIds")) (EVar "fields")))
(DFunDef false "patBinderIds" ((PCon "POr" (PCons (PVar "p") PWild))) (EApp (EVar "patBinderIds") (EVar "p")))
(DFunDef false "patBinderIds" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patBinderIds") (EVar "p")))
(DFunDef false "patBinderIds" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList)))) (EListLit))
(DTypeSig false "recFieldBinderIds" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "recFieldBinderIds" ((PCon "RecPatField" (PVar "l") PWild (PVar "b") (PCon "None"))) (EListLit (ETuple (EVar "l") (EVar "b"))))
(DFunDef false "recFieldBinderIds" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patBinderIds") (EVar "p")))
(DTypeSig false "stampRecFieldBy" (TyFun (TyFun (TyCon "String") (TyCon "BinderId")) (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "stampRecFieldBy" ((PVar "mint") (PCon "RecPatField" (PVar "l") (PVar "loc") PWild (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "loc")) (EApp (EVar "mint") (EVar "l"))) (EVar "None")))
(DFunDef false "stampRecFieldBy" ((PVar "mint") (PCon "RecPatField" (PVar "l") (PVar "loc") PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "loc")) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "bindUsedQualifiers" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "variantFieldTys" false) (mem "OpPlace" true) (mem "unwrittenOp" false) (mem "ImplSource" true) (mem "TyConOrigin" true) (mem "patHasAnnot" false) (mem "firstTyLoc" false) (mem "noDeclLoc" false) (mem "orElseLoc" false) (mem "bareDecl" false) (mem "declAttrs" false) (mem "stripLocE" false) (mem "stripLocP" false) (mem "placedPat" false) (mem "isPathThrough" false) (mem "noBinderId" false) (mem "unminted" false) (mem "BinderId" true) (mem "KindAnn" true) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "Loc" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "qualifiedLocal" false) (mem "preludeAlias" false) (mem "preludeQualified" false) (mem "guardMiss" false) (mem "tyConBuiltin" false) (mem "tyConUnresolved" false) (mem "dImplUnresolved" false) (mem "requireUnresolved" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Attr" true) (mem "Decl" true) (mem "DeriveRef" true) (mem "Route" true))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "joinWith" false) (mem "contains" false) (mem "allList" false) (mem "fallthroughName" false) (mem "sentinelExternName" false) (mem "setRefName" false) (mem "reverseL" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false) (mem "mapChildExprs" false) (mem "mapDeclBodies" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false) (mem "stripPrefix" false))))
(DTypeSig true "mapExpr" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "mapExpr" ((PVar "f") (PVar "e")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "x")) (EApp (EVar "f") (EApp (EApp (EVar "mapChildExprs") (EVar "go")) (EVar "x"))))) (DoExpr (EApp (EVar "go") (EVar "e")))))
(DTypeSig true "mapDecl" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "mapDecl" ((PVar "f")) (EApp (EVar "mapDeclBodies") (EApp (EVar "mapExpr") (EVar "f"))))
(DTypeSig true "mapProg" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "mapProg" ((PVar "f") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapDecl") (EVar "f"))) (EVar "prog")))
(DTypeSig false "callBin" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "callBin" ((PVar "fn") (PVar "a") (PVar "b")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "fn"))) (EVar "a"))) (EVar "b")))
(DTypeSig false "preludeRef" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "preludeRef" ((PVar "n")) (EApp (EVar "EVar") (EApp (EVar "preludeQualified") (EVar "n"))))
(DTypeSig false "callPrelude" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "callPrelude" ((PVar "fn") (PVar "a") (PVar "b")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "fn"))) (EVar "a"))) (EVar "b")))
(DTypeSig false "binOp" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "binOp" ((PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "a")) (EVar "b")) (EVar "unwrittenOp")))
(DTypeSig false "sectionOp" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "sectionOp" ((PVar "at") (PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "OpPlace") (EVar "at")) (EVar "unminted"))))
(DTypeSig false "intLit" (TyFun (TyCon "Int") (TyCon "Expr")))
(DFunDef false "intLit" ((PVar "n")) (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "unminted")) (ELit (LString ""))))
(DTypeSig false "derivedImpl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Decl")))))
(DFunDef false "derivedImpl" ((PVar "iface") (PVar "tyName") (PVar "methods")) (EApp (EApp (EVar "derivedAt") (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EVar "dImplUnresolved") (EVar "True")) (EVar "iface")) (EListLit (EApp (EApp (EVar "tyConUnresolved") (EVar "tyName")) (EVar "None")))) (EListLit)) (EVar "methods"))))
(DTypeSig false "derivedAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "derivedAt" ((PVar "loc") (PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "implSource" (EApp (EVar "DerivedImpl") (EVar "loc"))))))
(DFunDef false "derivedAt" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "binMethod" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "ImplMethod"))))))
(DFunDef false "binMethod" ((PVar "m") (PVar "a") (PVar "b") (PVar "body")) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "m")) (EListLit (EApp (EVar "genPVar") (EVar "a")) (EApp (EVar "genPVar") (EVar "b")))) (EVar "body")))
(DTypeSig false "rewriteSugar" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "rewriteSugar" ((PCon "EGuards" (PVar "arms"))) (EApp (EVar "guardsToCore") (EVar "arms")))
(DFunDef false "rewriteSugar" ((PCon "ESection" (PVar "s"))) (EApp (EApp (EVar "sectionToCore") (EVar "None")) (EVar "s")))
(DFunDef false "rewriteSugar" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "interpToCore") (EVar "parts")))
(DFunDef false "rewriteSugar" ((PCon "EBinOp" (PLit (LString ":=")) (PVar "lhs") (PVar "rhs") PWild)) (EApp (EApp (EApp (EVar "callBin") (EVar "setRefName")) (EVar "lhs")) (EVar "rhs")))
(DFunDef false "rewriteSugar" ((PCon "EIndex" (PVar "a") (PVar "i"))) (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "index"))) (EVar "a")) (EVar "i")))
(DFunDef false "rewriteSugar" ((PCon "ESlice" (PVar "a") (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PVar "hiEx") (EIf (EVar "incl") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "sliceInclusiveEnd")))) (EVar "hi")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "slice")))) (EVar "a"))) (EVar "lo"))) (EVar "hiEx")))))
(DFunDef false "rewriteSugar" ((PAs "lam" (PCon "ELam" (PVar "ps") (PVar "body")))) (EIf (EApp (EApp (EDictApp "any") (EVar "patHasAnnot")) (EVar "ps")) (EApp (EApp (EVar "eraseLamAnnots") (EVar "ps")) (EVar "body")) (EVar "lam")))
(DFunDef false "rewriteSugar" ((PAs "m" (PCon "EMatch" (PVar "e") (PVar "arms")))) (EIf (EApp (EApp (EDictApp "any") (EVar "armHasAnnot")) (EVar "arms")) (EApp (EApp (EVar "eraseMatchAnnots") (EVar "e")) (EVar "arms")) (EVar "m")))
(DFunDef false "rewriteSugar" ((PVar "e")) (EVar "e"))
(DTypeSig false "lowerSugar" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "lowerSugar" ((PCon "ELoc" (PVar "l") (PAs "written" (PCon "ESection" PWild)))) (EMatch (EApp (EApp (EVar "mapChildExprs") (EVar "lowerSugar")) (EVar "written")) (arm (PCon "ESection" (PVar "s")) () (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EVar "sectionToCore") (EApp (EVar "Some") (EVar "l"))) (EVar "s")))) (arm (PVar "other") () (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EVar "rewriteSugar") (EVar "other"))))))
(DFunDef false "lowerSugar" ((PVar "e")) (EApp (EVar "rewriteSugar") (EApp (EApp (EVar "mapChildExprs") (EVar "lowerSugar")) (EApp (EVar "shareUpdateBase") (EApp (EVar "rewriteAssignIndex") (EVar "e"))))))
(DTypeSig false "shareUpdateBase" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "shareUpdateBase" ((PAs "e" (PCon "ERecordUpdate" (PVar "base") (PVar "fields") (PVar "r")))) (EIf (EApp (EApp (EVar "copiesBase") (EVar "base")) (EVar "fields")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "updateBaseVar") (EVar "base"))) (DoExpr (EApp (EApp (EVar "letBase") (EVar "base")) (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rebaseField") (EVar "base")) (EVar "name"))) (EVar "fields"))) (EVar "r"))))) (EVar "e")))
(DFunDef false "shareUpdateBase" ((PAs "e" (PCon "EVariantUpdate" (PVar "c") (PVar "org") (PVar "base") (PVar "fields")))) (EIf (EApp (EApp (EVar "copiesBase") (EVar "base")) (EVar "fields")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "updateBaseVar") (EVar "base"))) (DoExpr (EApp (EApp (EVar "letBase") (EVar "base")) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "c")) (EVar "org")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rebaseField") (EVar "base")) (EVar "name"))) (EVar "fields")))))) (EVar "e")))
(DFunDef false "shareUpdateBase" ((PVar "e")) (EVar "e"))
(DTypeSig false "letBase" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "letBase" ((PVar "base") (PVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "updateBaseName")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "base")) (EVar "body")))
(DTypeSig false "updateBaseName" (TyCon "String"))
(DFunDef false "updateBaseName" () (EApp (EApp (EVar "genName") (ELit (LString "upd"))) (ELit (LString "base"))))
(DTypeSig false "updateBaseVar" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "updateBaseVar" ((PCon "ELoc" (PVar "loc") PWild)) (EApp (EApp (EVar "ELoc") (EVar "loc")) (EApp (EVar "EVar") (EVar "updateBaseName"))))
(DFunDef false "updateBaseVar" (PWild) (EApp (EVar "EVar") (EVar "updateBaseName")))
(DTypeSig false "copiesBase" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Bool"))))
(DFunDef false "copiesBase" ((PVar "base") (PVar "fields")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNamePath") (EVar "base"))) (EApp (EApp (EDictApp "any") (EApp (EVar "isPathThrough") (EVar "base"))) (EVar "fields"))))
(DTypeSig false "isNamePath" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNamePath" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "EFieldAccess" PWild (PLit (LString "value")) PWild) () (EVar "False")) (arm (PCon "EFieldAccess" (PVar "inner") PWild PWild) () (EApp (EVar "isNamePath") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "rebaseField" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign")))))
(DFunDef false "rebaseField" ((PVar "base") (PVar "name") (PVar "field")) (EIf (EApp (EApp (EVar "isPathThrough") (EVar "base")) (EVar "field")) (EApp (EApp (EVar "rebasePath") (EVar "name")) (EVar "field")) (EVar "field")))
(DTypeSig false "rebasePath" (TyFun (TyCon "Expr") (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign"))))
(DFunDef false "rebasePath" ((PVar "name") (PCon "FieldAssign" (PVar "f") (PCon "ERecordUpdate" (PAs "access" (PCon "EFieldAccess" PWild (PVar "step") (PVar "ev"))) (PVar "inner") (PVar "r")))) (EBlock (DoLet false false (PVar "access2") (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "name")) (EVar "step")) (EVar "ev"))) (DoExpr (EApp (EApp (EVar "FieldAssign") (EVar "f")) (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "access2")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "rebaseField") (EVar "access")) (EVar "access2"))) (EVar "inner"))) (EVar "r"))))))
(DFunDef false "rebasePath" (PWild (PVar "field")) (EVar "field"))
(DTypeSig false "rewriteAssignIndex" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "rewriteAssignIndex" ((PCon "EBinOp" (PLit (LString ":=")) (PVar "lhs") (PVar "v") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "assignIndexLhs") (EApp (EVar "stripLocE") (EVar "lhs"))) (EVar "lhs")) (EVar "v")) (EVar "r")))
(DFunDef false "rewriteAssignIndex" ((PVar "e")) (EVar "e"))
(DTypeSig false "assignIndexLhs" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "OpPlace") (TyCon "Expr"))))))
(DFunDef false "assignIndexLhs" ((PCon "EIndex" (PVar "a") (PVar "i")) PWild (PVar "v") PWild) (EApp (EApp (EVar "EApp") (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "setIndex"))) (EVar "a")) (EVar "i"))) (EVar "v")))
(DFunDef false "assignIndexLhs" (PWild (PVar "lhs") (PVar "v") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString ":="))) (EVar "lhs")) (EVar "v")) (EVar "r")))
(DTypeSig false "guardsToCore" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Expr")))
(DFunDef false "guardsToCore" ((PList)) (EVar "fallthrough"))
(DFunDef false "guardsToCore" ((PCons (PCon "GuardArm" (PVar "quals") (PVar "body")) (PVar "rest"))) (EApp (EApp (EApp (EVar "armChain") (EVar "quals")) (EVar "body")) (EApp (EVar "guardsToCore") (EVar "rest"))))
(DTypeSig false "fallthrough" (TyCon "Expr"))
(DFunDef false "fallthrough" () (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "fallthroughName"))) (EApp (EVar "ELit") (EVar "LUnit"))))
(DTypeSig false "armChain" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "armChain" ((PList) (PVar "body") PWild) (EVar "body"))
(DFunDef false "armChain" ((PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "qs")) (PVar "body") (PVar "els")) (EApp (EApp (EVar "eraseMatchAnnots") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "qs")) (EVar "body")) (EApp (EApp (EApp (EVar "Arm") (EVar "guardMiss")) (EListLit)) (EVar "els")))))
(DFunDef false "armChain" ((PVar "quals") (PVar "body") (PVar "els")) (EMatch (EApp (EVar "allConditions") (EVar "quals")) (arm (PCon "Some" (PVar "conditions")) () (EApp (EApp (EApp (EVar "EIf") (EApp (EVar "andAll") (EVar "conditions"))) (EVar "body")) (EVar "els"))) (arm (PCon "None") () (EApp (EApp (EVar "eraseMatchAnnots") (EApp (EVar "ELit") (EVar "LUnit"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "quals")) (EVar "body")) (EApp (EApp (EApp (EVar "Arm") (EVar "guardMiss")) (EListLit)) (EVar "els")))))))
(DTypeSig false "allConditions" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "allConditions" ((PVar "quals")) (EApp (EApp (EMethodRef "traverse") (EVar "condition")) (EVar "quals")))
(DTypeSig false "condition" (TyFun (TyCon "Guard") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "condition" ((PCon "GBool" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "condition" ((PCon "GBind" PWild PWild)) (EVar "None"))
(DTypeSig false "eraseLamAnnots" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "eraseLamAnnots" ((PVar "ps") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") PWild) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "ELam") (EVar "ps2")) (EApp (EApp (EVar "annotChecks") (EVar "checks")) (EVar "body"))))))
(DTypeSig false "eraseMatchAnnots" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Expr"))))
(DFunDef false "eraseMatchAnnots" ((PVar "e") (PVar "arms")) (EIf (EApp (EApp (EDictApp "any") (EVar "armHasAnnot")) (EVar "arms")) (EApp (EApp (EVar "EMatch") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "eraseArmAnnots")) (EVar "arms"))) (EApp (EApp (EVar "EMatch") (EVar "e")) (EVar "arms"))))
(DTypeSig false "armHasAnnot" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armHasAnnot" ((PCon "Arm" (PVar "p") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "patHasAnnot") (EVar "p")) (EApp (EApp (EDictApp "any") (EVar "guardHasAnnot")) (EVar "gs"))))
(DTypeSig false "guardHasAnnot" (TyFun (TyCon "Guard") (TyCon "Bool")))
(DFunDef false "guardHasAnnot" ((PCon "GBind" (PVar "p") PWild)) (EApp (EVar "patHasAnnot") (EVar "p")))
(DFunDef false "guardHasAnnot" ((PCon "GBool" PWild)) (EVar "False"))
(DTypeSig false "eraseArmAnnots" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseArmAnnots" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "checks") (PVar "n")) (EApp (EApp (EVar "annotsOut") (EVar "p")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EVar "p2")) (EApp (EApp (EVar "guardsAnnotsOut") (EVar "gs")) (EVar "n"))) (EApp (EApp (EVar "annotChecks") (EVar "checks")) (EVar "body"))))))
(DTypeSig false "guardsAnnotsOut" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Guard")))))
(DFunDef false "guardsAnnotsOut" ((PList) PWild) (EListLit))
(DFunDef false "guardsAnnotsOut" ((PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "n")) (EIf (EApp (EVar "patHasAnnot") (EVar "p")) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "p")) (EVar "n"))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p2")) (EVar "e")) (EBinOp "::" (EApp (EVar "annotGuard") (EVar "checks")) (EApp (EApp (EVar "guardsAnnotsOut") (EVar "rest")) (EVar "n2")))))) (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p")) (EVar "e")) (EApp (EApp (EVar "guardsAnnotsOut") (EVar "rest")) (EVar "n")))))
(DFunDef false "guardsAnnotsOut" ((PCons (PVar "g") (PVar "rest")) (PVar "n")) (EBinOp "::" (EVar "g") (EApp (EApp (EVar "guardsAnnotsOut") (EVar "rest")) (EVar "n"))))
(DTypeSig false "annotName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "annotName" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "$annot$")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "$"))))
(DTypeSig false "genName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "genName" ((PVar "family") (PVar "stem")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ""))))
(DTypeSig false "secA" (TyCon "String"))
(DFunDef false "secA" () (EApp (EApp (EVar "genName") (ELit (LString "sec"))) (ELit (LString "a"))))
(DTypeSig false "secB" (TyCon "String"))
(DFunDef false "secB" () (EApp (EApp (EVar "genName") (ELit (LString "sec"))) (ELit (LString "b"))))
(DTypeSig false "secS" (TyCon "String"))
(DFunDef false "secS" () (EApp (EApp (EVar "genName") (ELit (LString "sec"))) (ELit (LString "s"))))
(DTypeSig false "doX" (TyCon "String"))
(DFunDef false "doX" () (EApp (EApp (EVar "genName") (ELit (LString "do"))) (ELit (LString "x"))))
(DTypeSig false "derX" (TyCon "String"))
(DFunDef false "derX" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "x"))))
(DTypeSig false "derY" (TyCon "String"))
(DFunDef false "derY" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "y"))))
(DTypeSig false "derA" (TyCon "String"))
(DFunDef false "derA" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "a"))))
(DTypeSig false "derB" (TyCon "String"))
(DFunDef false "derB" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "b"))))
(DTypeSig false "derC" (TyCon "String"))
(DFunDef false "derC" () (EApp (EApp (EVar "genName") (ELit (LString "der"))) (ELit (LString "c"))))
(DTypeSig false "genPVar" (TyFun (TyCon "String") (TyCon "Pat")))
(DFunDef false "genPVar" ((PVar "name")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))
(DTypeSig false "annotsOut" (TyFun (TyCon "Pat") (TyFun (TyCon "Int") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "annotsOut" ((PCon "PAnn" (PVar "q") (PVar "t")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoExpr (EMatch (EVar "q2") (arm (PCon "PVar" (PVar "x") (PVar "at") PWild) () (ETuple (EVar "q2") (EBinOp "++" (EVar "checks") (EListLit (EApp (EApp (EApp (EVar "annotCheck") (EVar "x")) (EVar "at")) (EVar "t")))) (EVar "n2"))) (arm (PCon "PAs" (PVar "x") (PVar "at") PWild PWild) () (ETuple (EVar "q2") (EBinOp "++" (EVar "checks") (EListLit (EApp (EApp (EApp (EVar "annotCheck") (EVar "x")) (EVar "at")) (EVar "t")))) (EVar "n2"))) (arm PWild () (EBlock (DoLet false false (PVar "v") (EApp (EVar "annotName") (EVar "n2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EVar "q2")) (EBinOp "++" (EVar "checks") (EListLit (EApp (EApp (EApp (EVar "annotCheck") (EVar "v")) (EVar "noDeclLoc")) (EVar "t")))) (EBinOp "+" (EVar "n2") (ELit (LInt 1)))))))))))
(DFunDef false "annotsOut" ((PCon "PLoc" (PVar "l") (PVar "q")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EVar "placedPat") (EVar "l")) (EVar "q2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PCons" (PVar "h") (PVar "tl")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "h2") (PVar "c1") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EVar "h")) (EVar "n"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "tl")) (EVar "n1"))) (DoExpr (ETuple (EApp (EApp (EVar "PCons") (EVar "h2")) (EVar "t2")) (EBinOp "++" (EVar "c1") (EVar "c2")) (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PTuple" (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (ETuple (EApp (EVar "PTuple") (EVar "ps2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PList" (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (ETuple (EApp (EVar "PList") (EVar "ps2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "q")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EVar "q2")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PCon "POr" (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n"))) (DoExpr (EIf (EBinOp "==" (EVar "n2") (EVar "n")) (ETuple (EApp (EVar "POr") (EVar "ps2")) (EVar "checks") (EVar "n2")) (EApp (EApp (EVar "orAnnotsOut") (EVar "ps")) (EVar "n"))))))
(DFunDef false "annotsOut" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "fieldAnnotsOut") (EVar "fields")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EVar "fs2")) (EVar "open")) (EVar "checks") (EVar "n2")))))
(DFunDef false "annotsOut" ((PVar "p") (PVar "n")) (ETuple (EVar "p") (EListLit) (EVar "n")))
(DTypeSig false "annotsOutOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "annotsOutOf" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "annotsOutOf" ((PCons (PVar "p") (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EVar "p")) (EVar "n"))) (DoLet false false (PTuple (PVar "ps2") (PVar "c2") (PVar "n2")) (EApp (EApp (EVar "annotsOutOf") (EVar "ps")) (EVar "n1"))) (DoExpr (ETuple (EBinOp "::" (EVar "p2") (EVar "ps2")) (EBinOp "++" (EVar "c1") (EVar "c2")) (EVar "n2")))))
(DTypeSig false "fieldAnnotsOut" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "fieldAnnotsOut" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "fieldAnnotsOut" ((PCons (PCon "RecPatField" (PVar "k") (PVar "l") (PVar "bid") (PCon "Some" (PVar "q"))) (PVar "rest")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q2") (PVar "c1") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EVar "q")) (EVar "n"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2") (PVar "n2")) (EApp (EApp (EVar "fieldAnnotsOut") (EVar "rest")) (EVar "n1"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "q2"))) (EVar "rest2")) (EBinOp "++" (EVar "c1") (EVar "c2")) (EVar "n2")))))
(DFunDef false "fieldAnnotsOut" ((PCons (PVar "f") (PVar "rest")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "checks") (PVar "n2")) (EApp (EApp (EVar "fieldAnnotsOut") (EVar "rest")) (EVar "n"))) (DoExpr (ETuple (EBinOp "::" (EVar "f") (EVar "rest2")) (EVar "checks") (EVar "n2")))))
(DTypeSig false "orAnnotsOut" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Int")))))
(DFunDef false "orAnnotsOut" ((PVar "ps") (PVar "n")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "annotName") (EVar "n"))) (DoLet false false (PTuple (PVar "arms") (PVar "n2")) (EApp (EApp (EVar "orCheckArms") (EApp (EApp (EMethodRef "filter") (EVar "patHasAnnot")) (EVar "ps"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "check") (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "v"))) (EBinOp "++" (EVar "arms") (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "POr") (EApp (EApp (EDictApp "flatMap") (EVar "orAlternatives")) (EVar "ps")))) (EListLit (EVar "check")) (EVar "n2")))))
(DTypeSig false "orCheckArms" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Int")))))
(DFunDef false "orCheckArms" ((PList) (PVar "n")) (ETuple (EListLit) (EVar "n")))
(DFunDef false "orCheckArms" ((PCons (PVar "p") (PVar "ps")) (PVar "n")) (EBlock (DoLet false false (PTuple (PVar "q") (PVar "checks") (PVar "n1")) (EApp (EApp (EVar "annotsOut") (EApp (EVar "dropBinders") (EVar "p"))) (EVar "n"))) (DoLet false false (PTuple (PVar "arms") (PVar "n2")) (EApp (EApp (EVar "orCheckArms") (EVar "ps")) (EVar "n1"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "Arm") (EVar "q")) (EListLit (EApp (EVar "annotGuard") (EVar "checks")))) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "arms")) (EVar "n2")))))
(DTypeSig false "orAlternatives" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orAlternatives" ((PVar "p")) (EMatch (EApp (EVar "stripLocP") (EApp (EVar "dropAnnots") (EVar "p"))) (arm (PCon "POr" (PVar "qs")) () (EVar "qs")) (arm (PVar "q") () (EListLit (EVar "q")))))
(DTypeSig false "dropAnnots" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "dropAnnots" ((PCon "PAnn" (PVar "q") PWild)) (EApp (EVar "dropAnnots") (EVar "q")))
(DFunDef false "dropAnnots" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "dropAnnots")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PCons" (PVar "h") (PVar "tl"))) (EApp (EApp (EVar "PCons") (EApp (EVar "dropAnnots") (EVar "h"))) (EApp (EVar "dropAnnots") (EVar "tl"))))
(DFunDef false "dropAnnots" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "dropAnnots")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "dropAnnots")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PLoc" (PVar "l") (PVar "q"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EVar "dropAnnots") (EVar "q"))))
(DFunDef false "dropAnnots" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "q"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "dropAnnots") (EVar "q"))))
(DFunDef false "dropAnnots" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EDictApp "flatMap") (EVar "orAlternatives")) (EVar "ps"))))
(DFunDef false "dropAnnots" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "dropFieldAnnots")) (EVar "fields"))) (EVar "open")))
(DFunDef false "dropAnnots" ((PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig false "dropFieldAnnots" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "dropFieldAnnots" ((PCon "RecPatField" (PVar "k") (PVar "l") (PVar "bid") (PCon "Some" (PVar "q")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EApp (EVar "dropAnnots") (EVar "q")))))
(DFunDef false "dropFieldAnnots" ((PVar "f")) (EVar "f"))
(DTypeSig false "dropBinders" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "dropBinders" ((PCon "PVar" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "dropBinders" ((PCon "PAs" PWild PWild PWild (PVar "q"))) (EApp (EVar "dropBinders") (EVar "q")))
(DFunDef false "dropBinders" ((PCon "PLoc" (PVar "l") (PVar "q"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EVar "dropBinders") (EVar "q"))))
(DFunDef false "dropBinders" ((PCon "PAnn" (PVar "q") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "dropBinders") (EVar "q"))) (EVar "t")))
(DFunDef false "dropBinders" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "PCons" (PVar "h") (PVar "tl"))) (EApp (EApp (EVar "PCons") (EApp (EVar "dropBinders") (EVar "h"))) (EApp (EVar "dropBinders") (EVar "tl"))))
(DFunDef false "dropBinders" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "dropBinders")) (EVar "ps"))))
(DFunDef false "dropBinders" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "dropFieldBinders")) (EVar "fields"))) (EVar "open")))
(DFunDef false "dropBinders" ((PAs "p" (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig false "dropFieldBinders" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "dropFieldBinders" ((PCon "RecPatField" (PVar "k") (PVar "l") PWild (PCon "Some" (PVar "q")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EVar "dropBinders") (EVar "q")))))
(DFunDef false "dropFieldBinders" ((PCon "RecPatField" (PVar "k") (PVar "l") PWild (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "k")) (EVar "l")) (EVar "noBinderId")) (EApp (EVar "Some") (EVar "PWild"))))
(DTypeSig false "annotCheck" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Ty") (TyCon "Expr")))))
(DFunDef false "annotCheck" ((PVar "v") (PVar "at") (PVar "t")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EIf (EBinOp "==" (EVar "at") (EVar "noDeclLoc")) (EVar "None") (EApp (EVar "Some") (EVar "at"))))) (DoExpr (EApp (EApp (EVar "locatedAt") (EVar "site")) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EVar "locatedAt") (EApp (EApp (EMethodRef "map") (EVar "startOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "v")))) (EVar "t"))))))
(DTypeSig false "annotChecks" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "annotChecks" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "annotChecks" ((PCons (PVar "check") (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EVar "PWild")) (EVar "check")) (EApp (EApp (EVar "annotChecks") (EVar "rest")) (EVar "body"))))
(DTypeSig false "annotGuard" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Guard")))
(DFunDef false "annotGuard" ((PVar "checks")) (EApp (EVar "GBool") (EApp (EApp (EVar "annotChecks") (EVar "checks")) (EApp (EVar "ELit") (EApp (EVar "LBool") (EVar "True"))))))
(DTypeSig false "sectionToCore" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Section") (TyCon "Expr"))))
(DFunDef false "sectionToCore" ((PVar "site") (PCon "SecBare" (PVar "op") (PVar "at"))) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "secA")) (EApp (EVar "genPVar") (EVar "secB")))) (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "at")) (EVar "op")) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EMethodRef "map") (EVar "startOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secA")))) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EMethodRef "map") (EVar "endOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secB"))))))
(DFunDef false "sectionToCore" ((PVar "site") (PCon "SecRight" (PVar "op") (PVar "e") (PVar "at"))) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "secS")))) (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "at")) (EVar "op")) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EMethodRef "map") (EVar "startOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secS")))) (EVar "e"))))
(DFunDef false "sectionToCore" ((PVar "site") (PCon "SecLeft" (PVar "e") (PVar "op") (PVar "at"))) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "secS")))) (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "at")) (EVar "op")) (EVar "e")) (EApp (EApp (EVar "locatedAt") (EApp (EApp (EMethodRef "map") (EVar "endOf")) (EVar "site"))) (EApp (EVar "EVar") (EVar "secS"))))))
(DTypeSig false "startOf" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "startOf" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col")))
(DTypeSig false "endOf" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "endOf" ((PCon "Loc" (PVar "file") PWild PWild (PVar "line") (PVar "col"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col")))
(DTypeSig false "interpToCore" (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyCon "Expr")))
(DFunDef false "interpToCore" ((PVar "parts")) (EApp (EVar "concatStrings") (EApp (EApp (EMethodRef "map") (EVar "interpPartToExpr")) (EVar "parts"))))
(DTypeSig false "interpPartToExpr" (TyFun (TyCon "InterpPart") (TyCon "Expr")))
(DFunDef false "interpPartToExpr" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "s"))))
(DFunDef false "interpPartToExpr" ((PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "display")))) (EVar "e")))
(DTypeSig false "concatStrings" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "concatStrings" ((PList)) (EApp (EVar "ELit") (EApp (EVar "LString") (ELit (LString "")))))
(DFunDef false "concatStrings" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "concatStrings" ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "concatLeft") (EVar "first")) (EVar "rest")))
(DTypeSig false "concatLeft" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "concatLeft" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "concatLeft" ((PVar "acc") (PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "concatLeft") (EApp (EApp (EApp (EVar "binOp") (ELit (LString "++"))) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "rewriteDo" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "rewriteDo" ((PCon "EDo" (PVar "deferred") (PVar "stmts"))) (EApp (EApp (EVar "wrapDoOrigin") (EVar "stmts")) (EApp (EApp (EVar "lowerDo") (EVar "deferred")) (EVar "stmts"))))
(DFunDef false "rewriteDo" ((PVar "e")) (EVar "e"))
(DTypeSig true "notationMethods" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "notationMethods" ((PLit (LString "<-"))) (EListLit (ELit (LString "andThen")) (ELit (LString "deferThen"))))
(DFunDef false "notationMethods" ((PLit (LString "do"))) (EListLit (ELit (LString "andThen")) (ELit (LString "pure"))))
(DFunDef false "notationMethods" ((PLit (LString "defer"))) (EListLit (ELit (LString "deferThen")) (ELit (LString "deferPure"))))
(DFunDef false "notationMethods" ((PLit (LString "["))) (EListLit (ELit (LString "index")) (ELit (LString "setIndex")) (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString "]"))) (EListLit (ELit (LString "index")) (ELit (LString "setIndex")) (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString ".."))) (EListLit (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString "..="))) (EListLit (ELit (LString "slice"))))
(DFunDef false "notationMethods" ((PLit (LString ":="))) (EListLit (ELit (LString "setIndex"))))
(DFunDef false "notationMethods" ((PLit (LString "{"))) (EListLit (ELit (LString "fromEntries"))))
(DFunDef false "notationMethods" ((PLit (LString "}"))) (EListLit (ELit (LString "fromEntries"))))
(DFunDef false "notationMethods" ((PVar "token")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "\\{"))) (EVar "token")) (EBinOp "==" (EVar "token") (ELit (LString "\"")))) (EBinOp "==" (EVar "token") (ELit (LString "\"\"\"")))) (EListLit (ELit (LString "display")) (ELit (LString "append"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bindMethodName" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "bindMethodName" ((PCon "True")) (ELit (LString "deferThen")))
(DFunDef false "bindMethodName" ((PCon "False")) (ELit (LString "andThen")))
(DTypeSig false "pureMethodName" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "pureMethodName" ((PCon "True")) (ELit (LString "deferPure")))
(DFunDef false "pureMethodName" ((PCon "False")) (ELit (LString "pure")))
(DTypeSig false "wrapDoOrigin" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "wrapDoOrigin" ((PList (PCon "DoExpr" PWild)) (PVar "lowered")) (EVar "lowered"))
(DFunDef false "wrapDoOrigin" ((PVar "stmts") (PVar "lowered")) (EMatch (EApp (EVar "firstDoStmtLoc") (EVar "stmts")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "lowered"))) (arm (PCon "None") () (EVar "lowered"))))
(DTypeSig false "firstDoStmtLoc" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstDoStmtLoc" ((PList)) (EVar "None"))
(DFunDef false "firstDoStmtLoc" ((PCons (PVar "s") (PVar "rest"))) (EMatch (EApp (EVar "doStmtLoc") (EVar "s")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "firstDoStmtLoc") (EVar "rest")))))
(DTypeSig false "doStmtLoc" (TyFun (TyCon "DoStmt") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "doStmtLoc" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprLoc") (EVar "e")))
(DFunDef false "doStmtLoc" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "exprLoc") (EVar "e")))
(DFunDef false "doStmtLoc" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "exprLoc") (EVar "e")))
(DFunDef false "doStmtLoc" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprLoc") (EVar "e")))
(DTypeSig false "exprLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "exprLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "exprLoc") (EVar "f")))
(DFunDef false "exprLoc" (PWild) (EVar "None"))
(DTypeSig false "lowerDo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Expr"))))
(DFunDef false "lowerDo" (PWild (PList (PCon "DoExpr" (PVar "e")))) (EVar "e"))
(DFunDef false "lowerDo" ((PVar "d") (PList (PCon "DoBind" (PVar "pat") (PVar "e")))) (EApp (EApp (EApp (EApp (EVar "callAndThen") (EVar "d")) (EVar "e")) (EVar "pat")) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EApp (EVar "pureMethodName") (EVar "d")))) (EApp (EVar "ELit") (EVar "LUnit")))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "callAndThen") (EVar "d")) (EVar "e")) (EVar "PWild")) (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest"))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PCon "DoBind" (PVar "pat") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "callAndThen") (EVar "d")) (EVar "e")) (EVar "pat")) (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest"))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PCon "DoLet" PWild (PVar "isFun") (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "site")) (EVar "isFun")) (EVar "pat")) (EVar "e")) (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest")))) (DoExpr (EMatch (EVar "site") (arm (PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0))) () (EVar "lowered")) (arm PWild () (EApp (EApp (EVar "locatedAt") (EApp (EVar "doResultLoc") (EVar "rest"))) (EVar "lowered")))))))
(DFunDef false "lowerDo" (PWild (PList (PAs "s" (PCon "DoAssign" PWild PWild)))) (EApp (EVar "EBlock") (EListLit (EVar "s"))))
(DFunDef false "lowerDo" ((PVar "d") (PCons (PAs "s" (PCon "DoAssign" PWild PWild)) (PVar "rest"))) (EApp (EVar "EBlock") (EListLit (EVar "s") (EApp (EVar "DoExpr") (EApp (EApp (EVar "lowerDo") (EVar "d")) (EVar "rest"))))))
(DFunDef false "lowerDo" (PWild PWild) (EVar "fallthrough"))
(DTypeSig false "doResultLoc" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "doResultLoc" ((PCons (PCon "DoLet" PWild PWild PWild PWild PWild) (PVar "rest"))) (EApp (EVar "doResultLoc") (EVar "rest")))
(DFunDef false "doResultLoc" ((PCons (PCon "DoExpr" (PVar "e")) PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "doResultLoc" ((PCons (PCon "DoBind" PWild (PVar "e")) PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "doResultLoc" (PWild) (EVar "None"))
(DTypeSig false "locatedAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "locatedAt" ((PCon "Some" (PVar "l")) (PVar "e")) (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")))
(DFunDef false "locatedAt" ((PCon "None") (PVar "e")) (EVar "e"))
(DTypeSig true "exprSpanLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprSpanLoc" ((PVar "e")) (EApp (EVar "joinLocs") (EApp (EApp (EVar "outerLocs") (EVar "e")) (EListLit))))
(DTypeSig true "joinLocs" (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "joinLocs" ((PList)) (EVar "None"))
(DFunDef false "joinLocs" ((PCons (PVar "l") (PVar "ls"))) (EApp (EVar "Some") (EApp (EApp (EVar "widenLocs") (EVar "l")) (EVar "ls"))))
(DTypeSig false "widenLocs" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyCon "Loc"))))
(DFunDef false "widenLocs" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "widenLocs" ((PVar "acc") (PCons (PVar "l") (PVar "ls"))) (EApp (EApp (EVar "widenLocs") (EApp (EApp (EVar "widenLoc") (EVar "acc")) (EVar "l"))) (EVar "ls")))
(DTypeSig false "widenLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "widenLoc" ((PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (PCon "Loc" PWild (PVar "sl2") (PVar "sc2") (PVar "el2") (PVar "ec2"))) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "bc")) (EIf (EBinOp "||" (EBinOp "<" (EVar "sl2") (EVar "sl")) (EBinOp "&&" (EBinOp "==" (EVar "sl2") (EVar "sl")) (EBinOp "<" (EVar "sc2") (EVar "sc")))) (ETuple (EVar "sl2") (EVar "sc2")) (ETuple (EVar "sl") (EVar "sc")))) (DoLet false false (PTuple (PVar "xl") (PVar "xc")) (EIf (EBinOp "||" (EBinOp ">" (EVar "el2") (EVar "el")) (EBinOp "&&" (EBinOp "==" (EVar "el2") (EVar "el")) (EBinOp ">" (EVar "ec2") (EVar "ec")))) (ETuple (EVar "el2") (EVar "ec2")) (ETuple (EVar "el") (EVar "ec")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "bl")) (EVar "bc")) (EVar "xl")) (EVar "xc")))))
(DTypeSig false "outerLocs" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "Loc")))))
(DFunDef false "outerLocs" ((PCon "ELoc" (PVar "l") PWild) (PVar "acc")) (EBinOp "::" (EVar "l") (EVar "acc")))
(DFunDef false "outerLocs" ((PCon "EDoOrigin" (PVar "l") PWild) (PVar "acc")) (EBinOp "::" (EVar "l") (EVar "acc")))
(DFunDef false "outerLocs" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EVar "outerLocs") (EVar "f")) (EApp (EApp (EVar "outerLocs") (EVar "x")) (EVar "acc"))))
(DFunDef false "outerLocs" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EVar "outerLocs") (EVar "a")) (EApp (EApp (EVar "outerLocs") (EVar "b")) (EVar "acc"))))
(DFunDef false "outerLocs" ((PCon "EFieldAccess" (PVar "r") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "outerLocs") (EVar "r")) (EVar "acc")))
(DFunDef false "outerLocs" ((PVar "e") (PVar "acc")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EVar "acc"))) (DoLet false false PWild (EApp (EApp (EVar "mapChildExprs") (ELam ((PVar "child")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EApp (EVar "outerLocs") (EVar "child")) (EFieldAccess (EVar "found") "value")))) (DoExpr (EVar "child"))))) (EVar "e"))) (DoExpr (EFieldAccess (EVar "found") "value"))))
(DTypeSig false "callAndThen" (TyFun (TyCon "Bool") (TyFun (TyCon "Expr") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "callAndThen" ((PVar "d") (PVar "e") (PVar "pat") (PVar "body")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "exprSpanLoc") (EVar "e"))) (DoLet false false (PVar "cont") (EApp (EApp (EApp (EVar "doCont") (EVar "site")) (EVar "pat")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "locatedAt") (EVar "site")) (EMatch (EApp (EVar "exprLoc") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EVar "preludeRef") (EApp (EVar "bindMethodName") (EVar "d"))))) (EVar "e"))) (EVar "cont"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "callPrelude") (EApp (EVar "bindMethodName") (EVar "d"))) (EVar "e")) (EVar "cont"))))))))
(DTypeSig false "doCont" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "doCont" (PWild (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EVar "pat"))) (EVar "body")))
(DFunDef false "doCont" (PWild (POr (PCon "PWild") (PCon "PLoc" PWild (PCon "PWild"))) (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EVar "PWild"))) (EVar "body")))
(DFunDef false "doCont" ((PVar "site") (PVar "pat") (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EApp (EVar "genPVar") (EVar "doX")))) (EApp (EApp (EVar "locatedAt") (EVar "site")) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "doX"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EVar "body")))))))
(DTypeSig false "expandDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "expandDecl" ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataDerives" (PVar "derives"))) false))) (EBinOp "::" (EVariantUpdate "DData" (EVar "d") ((fa "dataDerives" (EListLit)))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "appliedParams") (EVar "params")) (EVar "variants"))) (EApp (EApp (EVar "deriveImpls") (EApp (EApp (EApp (EApp (EVar "deriveForData") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "variants"))) (EVar "derives")) (EListLit))))
(DFunDef false "expandDecl" ((PAs "d" (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false))) (EBinOp "::" (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeDerives" (EListLit)))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "appliedParams") (EVar "params")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty"))))))) (EApp (EApp (EVar "deriveImpls") (EApp (EApp (EApp (EApp (EApp (EVar "deriveForNewtype") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty"))) (EVar "derives")) (EListLit))))
(DFunDef false "expandDecl" ((PVar "d")) (EListLit (EVar "d")))
(DTypeSig false "deriveImpls" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "deriveImpls" (PWild (PList)) (EListLit))
(DFunDef false "deriveImpls" ((PVar "f") (PCons (PCon "DeriveRef" (PVar "name") (PVar "loc")) (PVar "ds"))) (EMatch (EApp (EVar "f") (EVar "name")) (arm (PCon "Some" (PVar "gen")) () (EBinOp "::" (EApp (EApp (EVar "derivedAt") (EVar "loc")) (EVar "gen")) (EApp (EApp (EVar "deriveImpls") (EVar "f")) (EVar "ds")))) (arm (PCon "None") () (EApp (EApp (EVar "deriveImpls") (EVar "f")) (EVar "ds")))))
(DTypeSig true "dataDerivers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Decl")))))))))
(DFunDef false "dataDerivers" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "variants")) (EListLit (ETuple (ELit (LString "Eq")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveEqData") (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Ord")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveOrdData") (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Debug")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EApp (EApp (EVar "deriveShowData") (ELit (LString "Debug"))) (ELit (LString "debug"))) (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Display")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EApp (EApp (EVar "deriveShowData") (ELit (LString "Display"))) (ELit (LString "display"))) (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Generic")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveGenericData") (EVar "name")) (EVar "variants"))))) (ETuple (ELit (LString "Hashable")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "applyDeriveParams") (EVar "name")) (EVar "params")) (EVar "kinds")) (EApp (EApp (EVar "deriveHashData") (EVar "name")) (EVar "variants")))))))
(DTypeSig false "lookupDeriver" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "Decl")))))
(DFunDef false "lookupDeriver" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupDeriver" ((PVar "n") (PCons (PTuple (PVar "k") (PVar "f")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "k")) (EApp (EVar "Some") (EApp (EVar "f") (ELit LUnit))) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupDeriver") (EVar "n")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "deriveForData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "deriveForData" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "iface")) (EApp (EApp (EVar "lookupDeriver") (EVar "iface")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "variants"))))
(DTypeSig true "newtypeDerivers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Decl"))))))))))
(DFunDef false "newtypeDerivers" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "con") (PVar "fty")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))))
(DTypeSig false "deriveForNewtype" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Decl")))))))))
(DFunDef false "deriveForNewtype" ((PVar "name") (PVar "params") (PVar "kinds") (PVar "con") (PVar "fty") (PVar "iface")) (EApp (EApp (EVar "lookupDeriver") (EVar "iface")) (EApp (EApp (EApp (EApp (EApp (EVar "newtypeDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty"))))
(DTypeSig true "checkDerives" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "checkDerives" ((PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "declDeriveErrors")) (EVar "decls")))
(DTypeSig false "declDeriveErrors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "declDeriveErrors" ((PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataDerives" (PVar "derives"))) false)) (EMatch (EVar "derives") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "supported") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "variants")))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "unknownDerive") (EVar "name")) (EVar "supported"))) (EVar "derives")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "appliedParamDerive") (EVar "name")) (EVar "supported")) (EApp (EApp (EVar "appliedParams") (EVar "params")) (EVar "variants")))) (EVar "derives"))))))))
(DFunDef false "declDeriveErrors" ((PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false)) (EMatch (EVar "derives") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "supported") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EApp (EVar "newtypeDerivers") (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty")))) (DoLet false false (PVar "applied") (EApp (EApp (EVar "appliedParams") (EVar "params")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty"))))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "unknownDerive") (EVar "name")) (EVar "supported"))) (EVar "derives")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "appliedParamDerive") (EVar "name")) (EVar "supported")) (EVar "applied"))) (EVar "derives"))))))))
(DFunDef false "declDeriveErrors" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declDeriveErrors") (EVar "d")))
(DFunDef false "declDeriveErrors" (PWild) (EListLit))
(DTypeSig false "unknownDerive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeriveRef") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "unknownDerive" ((PVar "tyName") (PVar "supported") (PCon "DeriveRef" (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "supported")) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (EApp (EApp (EApp (EVar "cannotDeriveMsg") (EVar "tyName")) (EVar "supported")) (EVar "n")) (EVar "loc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "appliedParamDerive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeriveRef") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "appliedParamDerive" ((PVar "tyName") (PVar "supported") (PCons (PVar "p") PWild) (PCon "DeriveRef" (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "supported")) (EListLit (ETuple (EApp (EApp (EApp (EVar "appliedParamMsg") (EVar "tyName")) (EVar "n")) (EVar "p")) (EVar "loc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appliedParamDerive" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "appliedParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "appliedParamMsg" ((PVar "tyName") (PVar "n") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot derive `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "`: a field applies the parameter `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` to arguments, and a derived impl asks `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` of each parameter alone; write `impl "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString " …)` by hand, with a `requires` on that field's type"))))
(DTypeSig false "appliedParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "appliedParams" ((PVar "params") (PVar "variants")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "appliedIn") (EVar "params"))) (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldTys")) (EVar "variants"))))
(DTypeSig false "appliedIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyApp" (PCon "TyVar" (PVar "p")) (PVar "x"))) (EBinOp "++" (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "params")) (EListLit (EVar "p")) (EListLit)) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "x"))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "f")) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "x"))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "a")) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "b"))))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "appliedIn") (EVar "params"))) (EVar "ts")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" ((PVar "params") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "appliedIn") (EVar "params")) (EVar "t")))
(DFunDef false "appliedIn" (PWild (POr (PCon "TyVar" PWild) (PRec "TyCon" () false) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "cannotDeriveMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "cannotDeriveMsg" ((PVar "tyName") (PVar "supported") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot derive `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "`; supported: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "supported")))) (ELit (LString ""))))
(DTypeSig false "applyDeriveParams" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "applyDeriveParams" ((PVar "name") (PVar "params") (PVar "kinds") (PAs "d" (PRec "DImpl" ((rf "iface" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "tys" (EListLit (EApp (EApp (EVar "appliedHead") (EVar "name")) (EVar "params")))) (fa "reqs" (EApp (EApp (EVar "paramRequires") (EVar "iface")) (EApp (EApp (EVar "typeKindedParams") (EVar "params")) (EVar "kinds")))))))
(DFunDef false "applyDeriveParams" (PWild PWild PWild (PVar "d")) (EVar "d"))
(DTypeSig true "typeKindedParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typeKindedParams" ((PCons PWild (PVar "ps")) (PCons (PCon "Some" (PCon "KindEffect")) (PVar "ks"))) (EApp (EApp (EVar "typeKindedParams") (EVar "ps")) (EVar "ks")))
(DFunDef false "typeKindedParams" ((PCons PWild (PVar "ps")) (PCons (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) (PVar "ks"))) (EApp (EApp (EVar "typeKindedParams") (EVar "ps")) (EVar "ks")))
(DFunDef false "typeKindedParams" ((PCons (PVar "p") (PVar "ps")) (PCons PWild (PVar "ks"))) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "typeKindedParams") (EVar "ps")) (EVar "ks"))))
(DFunDef false "typeKindedParams" ((PVar "ps") (PList)) (EVar "ps"))
(DFunDef false "typeKindedParams" ((PList) PWild) (EListLit))
(DTypeSig false "appliedHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "appliedHead" ((PVar "name") (PVar "params")) (EApp (EApp (EVar "appliedHeadGo") (EApp (EApp (EVar "tyConUnresolved") (EVar "name")) (EVar "None"))) (EVar "params")))
(DTypeSig false "appliedHeadGo" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "appliedHeadGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "appliedHeadGo" ((PVar "acc") (PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EVar "appliedHeadGo") (EApp (EApp (EVar "TyApp") (EVar "acc")) (EApp (EVar "TyVar") (EVar "p")))) (EVar "ps")))
(DTypeSig false "paramRequires" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Require")))))
(DFunDef false "paramRequires" ((PVar "iface") (PVar "params")) (EApp (EApp (EMethodRef "map") (EApp (EVar "paramReq") (EVar "iface"))) (EVar "params")))
(DTypeSig false "paramReq" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Require"))))
(DFunDef false "paramReq" ((PVar "iface") (PVar "p")) (EApp (EApp (EApp (EVar "requireUnresolved") (EVar "iface")) (EListLit (EApp (EVar "TyVar") (EVar "p")))) (EVar "None")))
(DTypeSig false "conArity" (TyFun (TyCon "Variant") (TyCon "Int")))
(DFunDef false "conArity" ((PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EVar "listLen") (EVar "tys")))
(DFunDef false "conArity" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EVar "listLen") (EVar "fs")))
(DTypeSig false "genVars" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "genVars" ((PVar "prefix") (PVar "n")) (EApp (EApp (EApp (EVar "genVarsGo") (EVar "prefix")) (ELit (LInt 0))) (EVar "n")))
(DTypeSig false "genVarsGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "genVarsGo" ((PVar "prefix") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EVar "prefix") (EApp (EVar "intToString") (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "conBindPat" (TyFun (TyCon "Variant") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Pat"))))
(DFunDef false "conBindPat" ((PCon "Variant" (PVar "cname") (PCon "ConPos" PWild)) (PVar "vars")) (EApp (EApp (EApp (EVar "PCon") (EVar "cname")) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "genPVar")) (EVar "vars"))))
(DFunDef false "conBindPat" ((PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fs") PWild)) (PVar "vars")) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "cname")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "recPatFields") (EVar "fs")) (EVar "vars"))) (EVar "False")))
(DTypeSig false "recPatFields" (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RecPatField")))))
(DFunDef false "recPatFields" ((PList) PWild) (EListLit))
(DFunDef false "recPatFields" (PWild (PList)) (EListLit))
(DFunDef false "recPatFields" ((PCons (PCon "Field" (PVar "n") PWild) (PVar "fs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EVar "genPVar") (EVar "v")))) (EApp (EApp (EVar "recPatFields") (EVar "fs")) (EVar "vs"))))
(DTypeSig false "deriveShowData" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))))
(DFunDef false "deriveShowData" ((PVar "iface") (PVar "callName") (PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (EVar "iface")) (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (EVar "callName")) (EListLit (EApp (EVar "genPVar") (EVar "derX")))) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "derX"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "showArm") (EVar "callName"))) (EVar "variants")))))))
(DTypeSig false "showArm" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyCon "Arm"))))
(DFunDef false "showArm" ((PVar "callName") (PAs "v" (PCon "Variant" (PVar "cname") (PVar "payload")))) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EVar "vars"))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "showBody") (EVar "callName")) (EVar "cname")) (EVar "payload")) (EVar "vars"))))))
(DTypeSig false "showBody" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr"))))))
(DFunDef false "showBody" (PWild (PVar "cname") PWild (PList)) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "cname"))))
(DFunDef false "showBody" ((PVar "callName") (PVar "cname") (PCon "ConNamed" (PVar "fs") PWild) (PCons (PVar "v") (PVar "vs"))) (EApp (EVar "concatStrings") (EBinOp "::" (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EVar "cname") (ELit (LString " {"))))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "showNamedParts") (EVar "callName")) (ELit (LInt 0))) (EVar "fs")) (EBinOp "::" (EVar "v") (EVar "vs"))) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (ELit (LString " }")))))))))
(DFunDef false "showBody" ((PVar "callName") (PVar "cname") PWild (PCons (PVar "v") (PVar "vs"))) (EApp (EVar "concatStrings") (EBinOp "::" (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EVar "cname") (ELit (LString " "))))) (EApp (EApp (EApp (EVar "showFieldParts") (EVar "callName")) (ELit (LInt 0))) (EBinOp "::" (EVar "v") (EVar "vs"))))))
(DTypeSig false "showFieldParts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "showFieldParts" (PWild PWild (PList)) (EListLit))
(DFunDef false "showFieldParts" ((PVar "callName") (PVar "i") (PCons (PVar "v") (PVar "vs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "showFieldPart") (EVar "callName")) (EVar "i")) (EVar "v")) (EApp (EApp (EApp (EVar "showFieldParts") (EVar "callName")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "vs"))))
(DTypeSig false "showFieldPart" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "showFieldPart" ((PVar "callName") (PLit (LInt 0)) (PVar "v")) (EListLit (EApp (EApp (EVar "wrappedFieldCall") (EVar "callName")) (EVar "v"))))
(DFunDef false "showFieldPart" ((PVar "callName") PWild (PVar "v")) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (ELit (LString " ")))) (EApp (EApp (EVar "wrappedFieldCall") (EVar "callName")) (EVar "v"))))
(DTypeSig false "wrappedFieldCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expr"))))
(DFunDef false "wrappedFieldCall" ((PVar "callName") (PVar "v")) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EApp (EVar "fieldWrapName") (EVar "callName")))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "callName"))) (EApp (EVar "EVar") (EVar "v")))))
(DTypeSig false "fieldWrapName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fieldWrapName" ((PLit (LString "debug"))) (ELit (LString "derivedDebugWrap")))
(DFunDef false "fieldWrapName" (PWild) (ELit (LString "derivedDisplayWrap")))
(DTypeSig false "showNamedParts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))))
(DFunDef false "showNamedParts" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "showNamedParts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "showNamedParts" ((PVar "callName") (PVar "i") (PCons (PCon "Field" (PVar "fn") PWild) (PVar "fs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "showNamedPart") (EVar "callName")) (EVar "i")) (EVar "fn")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "showNamedParts") (EVar "callName")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "fs")) (EVar "vs"))))
(DTypeSig false "showNamedPart" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr")))))))
(DFunDef false "showNamedPart" ((PVar "callName") (PLit (LInt 0)) (PVar "fn") (PVar "v")) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " = "))))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "callName"))) (EApp (EVar "EVar") (EVar "v")))))
(DFunDef false "showNamedPart" ((PVar "callName") PWild (PVar "fn") (PVar "v")) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " = "))))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (EVar "callName"))) (EApp (EVar "EVar") (EVar "v")))))
(DTypeSig false "deriveEqData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveEqData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Eq"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EApp (EVar "binMethod") (ELit (LString "eq"))) (EVar "derX")) (EVar "derY")) (EApp (EApp (EVar "EMatch") (EApp (EVar "ETuple") (EListLit (EApp (EVar "EVar") (EVar "derX")) (EApp (EVar "EVar") (EVar "derY"))))) (EApp (EVar "eqArms") (EVar "variants")))))))
(DTypeSig false "eqArms" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "eqArms" ((PVar "variants")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "variants")) (ELit (LInt 1))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "eqSameConArm")) (EVar "variants")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "PTuple") (EListLit (EVar "PWild") (EVar "PWild")))) (EListLit)) (EApp (EVar "EVar") (ELit (LString "False")))))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (EVar "eqSameConArm")) (EVar "variants")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "eqSameConArm" (TyFun (TyCon "Variant") (TyCon "Arm")))
(DFunDef false "eqSameConArm" ((PAs "v" (PCon "Variant" PWild PWild))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "conArity") (EVar "v"))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "PTuple") (EListLit (EApp (EApp (EVar "conBindPat") (EVar "v")) (EApp (EApp (EVar "genVars") (EVar "derA")) (EVar "n"))) (EApp (EApp (EVar "conBindPat") (EVar "v")) (EApp (EApp (EVar "genVars") (EVar "derB")) (EVar "n")))))) (EListLit)) (EApp (EApp (EApp (EVar "eqBody") (EVar "n")) (EApp (EApp (EVar "genVars") (EVar "derA")) (EVar "n"))) (EApp (EApp (EVar "genVars") (EVar "derB")) (EVar "n")))))))
(DTypeSig false "eqBody" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr")))))
(DFunDef false "eqBody" ((PLit (LInt 0)) PWild PWild) (EApp (EVar "EVar") (ELit (LString "True"))))
(DFunDef false "eqBody" (PWild (PVar "avars") (PVar "bvars")) (EApp (EVar "andAll") (EApp (EApp (EVar "zipEqCalls") (EVar "avars")) (EVar "bvars"))))
(DTypeSig false "zipEqCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "zipEqCalls" ((PList) PWild) (EListLit))
(DFunDef false "zipEqCalls" (PWild (PList)) (EListLit))
(DFunDef false "zipEqCalls" ((PCons (PVar "a") (PVar "arest")) (PCons (PVar "b") (PVar "brest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "eq"))) (EApp (EVar "EVar") (EVar "a"))) (EApp (EVar "EVar") (EVar "b"))) (EApp (EApp (EVar "zipEqCalls") (EVar "arest")) (EVar "brest"))))
(DTypeSig false "andAll" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "andAll" ((PList)) (EApp (EVar "EVar") (ELit (LString "True"))))
(DFunDef false "andAll" ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "andLeft") (EVar "first")) (EVar "rest")))
(DTypeSig false "andLeft" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "andLeft" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "andLeft" ((PVar "acc") (PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "andLeft") (EApp (EApp (EApp (EVar "binOp") (ELit (LString "&&"))) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "deriveOrdData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveOrdData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Ord"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EApp (EVar "binMethod") (ELit (LString "compare"))) (EVar "derX")) (EVar "derY")) (EApp (EApp (EVar "EMatch") (EApp (EVar "ETuple") (EListLit (EApp (EVar "EVar") (EVar "derX")) (EApp (EVar "EVar") (EVar "derY"))))) (EApp (EVar "ordArms") (EVar "variants")))))))
(DTypeSig false "ordArms" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "ordArms" ((PVar "variants")) (EBlock (DoLet false false (PVar "indexed") (EApp (EApp (EVar "indexFrom") (ELit (LInt 0))) (EVar "variants"))) (DoExpr (EIf (EBinOp "<=" (EApp (EVar "listLen") (EVar "variants")) (EVar "ordPairLimit")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ordRow") (EVar "indexed"))) (EVar "indexed")) (EBlock (DoLet false false (PVar "withFields") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "v"))) (EBinOp ">" (EApp (EVar "conArity") (EVar "v")) (ELit (LInt 0))))) (EVar "indexed"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "v"))) (EApp (EApp (EApp (EVar "ordCell") (EVar "i")) (EVar "v")) (ETuple (EVar "i") (EVar "v"))))) (EVar "withFields")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "ordByPlace") (EVar "indexed")))))))))))
(DTypeSig false "ordPairLimit" (TyCon "Int"))
(DFunDef false "ordPairLimit" () (ELit (LInt 20)))
(DTypeSig false "ordByPlace" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Variant"))) (TyCon "Expr")))
(DFunDef false "ordByPlace" ((PVar "indexed")) (EBlock (DoLet false false (PVar "place") (ELam ((PVar "subject")) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "subject"))) (EApp (EApp (EMethodRef "map") (EVar "placeArm")) (EVar "indexed"))))) (DoExpr (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "compare"))) (EApp (EApp (EVar "EAnnot") (EApp (EVar "place") (EVar "derX"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None")))) (EApp (EVar "place") (EVar "derY"))))))
(DTypeSig false "placeArm" (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyCon "Arm")))
(DFunDef false "placeArm" ((PTuple (PVar "i") (PVar "v"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v"))))) (EListLit)) (EApp (EVar "intLit") (EVar "i"))))
(DTypeSig false "indexFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "a"))))))
(DFunDef false "indexFrom" (PWild (PList)) (EListLit))
(DFunDef false "indexFrom" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EApp (EApp (EVar "indexFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "xs"))))
(DTypeSig false "ordRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Variant"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "ordRow" ((PVar "indexed") (PTuple (PVar "i") (PVar "vi"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ordCell") (EVar "i")) (EVar "vi"))) (EVar "indexed")))
(DTypeSig false "ordCell" (TyFun (TyCon "Int") (TyFun (TyCon "Variant") (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyCon "Arm")))))
(DFunDef false "ordCell" ((PVar "i") (PVar "vi") (PTuple (PVar "j") (PVar "vj"))) (EBlock (DoLet false false (PVar "avars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "vi")))) (DoLet false false (PVar "bvars") (EApp (EApp (EVar "genVars") (EVar "derB")) (EApp (EVar "conArity") (EVar "vj")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "PTuple") (EListLit (EApp (EApp (EVar "conBindPat") (EVar "vi")) (EVar "avars")) (EApp (EApp (EVar "conBindPat") (EVar "vj")) (EVar "bvars"))))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "ordBody") (EVar "i")) (EVar "j")) (EVar "avars")) (EVar "bvars"))))))
(DTypeSig false "ordBody" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr"))))))
(DFunDef false "ordBody" ((PVar "i") (PVar "j") (PVar "avars") (PVar "bvars")) (EIf (EBinOp "<" (EVar "i") (EVar "j")) (EApp (EVar "EVar") (ELit (LString "Lt"))) (EIf (EBinOp ">" (EVar "i") (EVar "j")) (EApp (EVar "EVar") (ELit (LString "Gt"))) (EIf (EVar "otherwise") (EApp (EVar "lexCompareExprs") (EApp (EApp (EVar "zipExprPairs") (EVar "avars")) (EVar "bvars"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "zipExprPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "zipExprPairs" ((PList) PWild) (EListLit))
(DFunDef false "zipExprPairs" (PWild (PList)) (EListLit))
(DFunDef false "zipExprPairs" ((PCons (PVar "a") (PVar "arest")) (PCons (PVar "b") (PVar "brest"))) (EBinOp "::" (ETuple (EApp (EVar "EVar") (EVar "a")) (EApp (EVar "EVar") (EVar "b"))) (EApp (EApp (EVar "zipExprPairs") (EVar "arest")) (EVar "brest"))))
(DTypeSig false "lexCompareExprs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyCon "Expr")))
(DFunDef false "lexCompareExprs" ((PList)) (EApp (EVar "EVar") (ELit (LString "Eq"))))
(DFunDef false "lexCompareExprs" ((PList (PTuple (PVar "ea") (PVar "eb")))) (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "compare"))) (EVar "ea")) (EVar "eb")))
(DFunDef false "lexCompareExprs" ((PCons (PTuple (PVar "ea") (PVar "eb")) (PVar "rest"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EApp (EVar "callPrelude") (ELit (LString "compare"))) (EVar "ea")) (EVar "eb"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EApp (EVar "PCon") (ELit (LString "Eq"))) (EVar "OriginUnresolved")) (EListLit))) (EListLit)) (EApp (EVar "lexCompareExprs") (EVar "rest"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "genPVar") (EVar "derC"))) (EListLit)) (EApp (EVar "EVar") (EVar "derC"))))))
(DTypeSig false "deriveHashData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveHashData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Hashable"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (ELit (LString "hash"))) (EListLit (EApp (EVar "genPVar") (EVar "derX")))) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "derX"))) (EApp (EApp (EMethodRef "map") (EVar "hashArm")) (EApp (EApp (EVar "indexFrom") (ELit (LInt 0))) (EVar "variants"))))))))
(DTypeSig false "hashArm" (TyFun (TyTuple (TyCon "Int") (TyCon "Variant")) (TyCon "Arm")))
(DFunDef false "hashArm" ((PTuple (PVar "i") (PVar "v"))) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EVar "vars"))) (EListLit)) (EApp (EApp (EVar "hashFold") (EApp (EVar "intLit") (EVar "i"))) (EVar "vars"))))))
(DTypeSig false "hashFold" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr"))))
(DFunDef false "hashFold" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "hashFold" ((PVar "acc") (PCons (PVar "v") (PVar "vs"))) (EApp (EApp (EVar "hashFold") (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "derivedHashStep")))) (EVar "acc"))) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "hash")))) (EApp (EVar "EVar") (EVar "v"))))) (EVar "vs")))
(DTypeSig false "deriveGenericData" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Decl"))))
(DFunDef false "deriveGenericData" ((PVar "name") (PVar "variants")) (EApp (EApp (EApp (EVar "derivedImpl") (ELit (LString "Generic"))) (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (ELit (LString "toRep"))) (EListLit (EApp (EVar "genPVar") (EVar "derX")))) (EApp (EApp (EVar "EMatch") (EApp (EVar "EVar") (EVar "derX"))) (EApp (EApp (EMethodRef "map") (EVar "genericArm")) (EVar "variants")))))))
(DTypeSig false "genericArm" (TyFun (TyCon "Variant") (TyCon "Arm")))
(DFunDef false "genericArm" ((PAs "v" (PCon "Variant" (PVar "cname") (PVar "payload")))) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "genVars") (EVar "derA")) (EApp (EVar "conArity") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "conBindPat") (EVar "v")) (EVar "vars"))) (EListLit)) (EApp (EApp (EApp (EVar "genericRep") (EVar "cname")) (EVar "payload")) (EVar "vars"))))))
(DTypeSig false "genericRep" (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr")))))
(DFunDef false "genericRep" ((PVar "cname") (PCon "ConNamed" (PVar "fs") PWild) (PVar "vars")) (EApp (EApp (EApp (EVar "callBin") (ELit (LString "RRecord"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "cname")))) (EApp (EVar "EListLit") (EApp (EApp (EVar "genericRFields") (EVar "fs")) (EVar "vars")))))
(DFunDef false "genericRep" ((PVar "cname") PWild (PVar "vars")) (EApp (EApp (EApp (EVar "callBin") (ELit (LString "RCon"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "cname")))) (EApp (EVar "EListLit") (EApp (EApp (EMethodRef "map") (EVar "repOf")) (EVar "vars")))))
(DTypeSig false "genericRFields" (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "genericRFields" ((PList) PWild) (EListLit))
(DFunDef false "genericRFields" (PWild (PList)) (EListLit))
(DFunDef false "genericRFields" ((PCons (PCon "Field" (PVar "fn") PWild) (PVar "fs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "ERecordCreate") (ELit (LString "RField"))) (EVar "OriginUnresolved")) (EListLit (EApp (EApp (EVar "FieldAssign") (ELit (LString "fieldName"))) (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "fn")))) (EApp (EApp (EVar "FieldAssign") (ELit (LString "fieldRep"))) (EApp (EVar "repOf") (EVar "v"))))) (EApp (EApp (EVar "genericRFields") (EVar "fs")) (EVar "vs"))))
(DTypeSig false "repOf" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "repOf" ((PVar "x")) (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "toRep")))) (EApp (EVar "EVar") (EVar "x"))))
(DTypeSig false "mergeIfaceDefaults" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "mergeIfaceDefaults" ((PVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "mergeIfaceDecl")) (EVar "prog")))
(DTypeSig false "mergeIfaceDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "mergeIfaceDecl" ((PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EVar "mergeIfaceMethods") (EVar "methods"))))))
(DFunDef false "mergeIfaceDecl" ((PAs "d" (POr (PCon "DAttrib" PWild PWild) (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "mergeIfaceMethods" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "mergeIfaceMethods" ((PVar "methods")) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertMethod")) (ERecordCreate "MergedMethods" ((fa "byName" (EVar "omEmpty")) (fa "order" (EListLit)) (fa "lastDefault" (ELit (LString ""))) (fa "apart" (EListLit))))) (EVar "methods"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "methodAt") (EFieldAccess (EVar "merged") "byName"))) (EApp (EVar "reverseL") (EFieldAccess (EVar "merged") "order"))) (EApp (EVar "reverseL") (EFieldAccess (EVar "merged") "apart"))))))
(DData Private "MergedMethods" () ((variant "MergedMethods" (ConNamed (field "byName" (TyApp (TyCon "OrdMap") (TyCon "IfaceMethod"))) (field "order" (TyApp (TyCon "List") (TyCon "String"))) (field "lastDefault" (TyCon "String")) (field "apart" (TyApp (TyCon "List") (TyCon "IfaceMethod")))))) ())
(DTypeSig false "methodAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "IfaceMethod")) (TyFun (TyCon "String") (TyCon "IfaceMethod"))))
(DFunDef false "methodAt" ((PVar "byName") (PVar "n")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "mergeIfaceMethods: unreachable — name inserted but missing"))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))
(DTypeSig false "insertMethod" (TyFun (TyCon "MergedMethods") (TyFun (TyCon "IfaceMethod") (TyCon "MergedMethods"))))
(DFunDef false "insertMethod" ((PVar "acc") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "methodName") (EVar "m"))) (DoLet false false (PVar "last") (EIf (EApp (EVar "hasDefault") (EVar "m")) (EVar "name") (EFieldAccess (EVar "acc") "lastDefault"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "acc") "byName")) (arm (PCon "None") () (ERecordUpdate (EVar "acc") ((fa "byName" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "m")) (EFieldAccess (EVar "acc") "byName"))) (fa "order" (EBinOp "::" (EVar "name") (EFieldAccess (EVar "acc") "order"))) (fa "lastDefault" (EVar "last"))))) (arm (PCon "Some" (PVar "prev")) ((GBool (EBinOp "&&" (EApp (EVar "hasSignature") (EVar "prev")) (EApp (EVar "hasSignature") (EVar "m"))))) (ERecordUpdate (EVar "acc") ((fa "apart" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "acc") "apart"))) (fa "lastDefault" (EVar "last"))))) (arm (PCon "Some" (PVar "prev")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "hasDefault") (EVar "prev")) (EApp (EVar "hasDefault") (EVar "m"))) (EBinOp "/=" (EFieldAccess (EVar "acc") "lastDefault") (EVar "name"))))) (ERecordUpdate (EVar "acc") ((fa "apart" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "acc") "apart"))) (fa "lastDefault" (EVar "last"))))) (arm (PCon "Some" (PVar "prev")) () (ERecordUpdate (EVar "acc") ((fa "byName" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "mergeTwo") (EVar "prev")) (EVar "m"))) (EFieldAccess (EVar "acc") "byName"))) (fa "lastDefault" (EVar "last")))))))))
(DTypeSig false "hasDefault" (TyFun (TyCon "IfaceMethod") (TyCon "Bool")))
(DFunDef false "hasDefault" ((PCon "IfaceMethod" PWild PWild (PVar "def") PWild)) (EApp (EVar "isSome") (EVar "def")))
(DTypeSig false "hasSignature" (TyFun (TyCon "IfaceMethod") (TyCon "Bool")))
(DFunDef false "hasSignature" ((PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild)) (EVar "False"))
(DFunDef false "hasSignature" (PWild) (EVar "True"))
(DTypeSig false "mergeTwo" (TyFun (TyCon "IfaceMethod") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "mergeTwo" ((PCon "IfaceMethod" (PVar "n") (PVar "prevTy") (PVar "prevDef") (PVar "prevLoc")) (PCon "IfaceMethod" PWild (PVar "mTy") (PVar "mDef") (PVar "mLoc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EApp (EApp (EVar "mergedType") (EVar "prevTy")) (EVar "mTy"))) (EApp (EApp (EVar "mergedDefault") (EVar "prevDef")) (EVar "mDef"))) (EApp (EApp (EVar "mergedLoc") (EVar "prevLoc")) (EVar "mLoc"))))
(DTypeSig false "mergedType" (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mergedType" ((PCon "TyVar" (PLit (LString "_"))) (PVar "mTy")) (EVar "mTy"))
(DFunDef false "mergedType" ((PVar "prevTy") PWild) (EVar "prevTy"))
(DTypeSig false "mergedDefault" (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyApp (TyCon "Option") (TyCon "MethodDefault")))))
(DFunDef false "mergedDefault" ((PCon "Some" (PCon "MethodDefault" (PVar "prev"))) (PCon "Some" (PCon "MethodDefault" (PVar "more")))) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EBinOp "++" (EVar "prev") (EVar "more")))))
(DFunDef false "mergedDefault" ((PCon "Some" (PVar "d")) (PCon "None")) (EApp (EVar "Some") (EVar "d")))
(DFunDef false "mergedDefault" ((PCon "None") (PVar "mDef")) (EVar "mDef"))
(DTypeSig false "mergedLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "mergedLoc" ((PCon "Some" (PVar "l")) PWild) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mergedLoc" ((PCon "None") (PVar "mLoc")) (EVar "mLoc"))
(DTypeSig false "methodName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "methodName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "concatMapDecl" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "concatMapDecl" ((PVar "f") (PVar "prog")) (EApp (EVar "concatLists") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "prog"))))
(DTypeSig false "concatLists" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "concatLists" ((PList)) (EListLit))
(DFunDef false "concatLists" ((PCons (PVar "xs") (PVar "rest"))) (EBinOp "++" (EVar "xs") (EApp (EVar "concatLists") (EVar "rest"))))
(DTypeSig true "collectRecordNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectRecordNames" ((PList)) (EListLit))
(DFunDef false "collectRecordNames" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "variants"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EVar "conNamedCtorNames") (EVar "variants")) (EApp (EVar "collectRecordNames") (EVar "rest"))))
(DFunDef false "collectRecordNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "collectRecordNames") (EVar "rest")))
(DTypeSig false "conNamedCtorNames" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "conNamedCtorNames" ((PList)) (EListLit))
(DFunDef false "conNamedCtorNames" ((PCons (PCon "Variant" (PVar "n") (PCon "ConNamed" PWild PWild)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "conNamedCtorNames") (EVar "rest"))))
(DFunDef false "conNamedCtorNames" ((PCons (PCon "Variant" PWild (PCon "ConPos" PWild)) (PVar "rest"))) (EApp (EVar "conNamedCtorNames") (EVar "rest")))
(DTypeSig false "rewriteRecordPun" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "rewriteRecordPun" ((PVar "recordNames") (PCon "ESetLit" (PVar "name") (PVar "items"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "recordNames")) (EBinOp ">" (EApp (EVar "listLen") (EVar "items")) (ELit (LInt 0)))) (EApp (EApp (EVar "allList") (EVar "isVarExpr")) (EVar "items"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "name")) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "punField")) (EVar "items"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rewriteRecordPun" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isVarExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isVarExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isVarExpr") (EVar "e")))
(DFunDef false "isVarExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isVarExpr") (EVar "e")))
(DFunDef false "isVarExpr" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "isVarExpr" (PWild) (EVar "False"))
(DTypeSig false "punField" (TyFun (TyCon "Expr") (TyCon "FieldAssign")))
(DFunDef false "punField" ((PVar "e")) (EMatch (EApp (EVar "punName") (EVar "e")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "FieldAssign") (ELit (LString ""))) (EApp (EVar "EVar") (ELit (LString "")))))))
(DTypeSig false "punName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "punName" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "punName") (EVar "e")))
(DFunDef false "punName" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "punName") (EVar "e")))
(DFunDef false "punName" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "punName" (PWild) (EVar "None"))
(DTypeSig true "punImportedRecords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "punImportedRecords" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "punImportedRecords" ((PVar "records") (PVar "prog")) (ELetGroup ((lgb "go" (clause ((PVar "e")) (EMatch (EApp (EApp (EVar "punOfLoweredSet") (EVar "records")) (EVar "e")) (arm (PCon "Some" (PVar "pun")) () (EVar "pun")) (arm (PCon "None") () (EApp (EApp (EVar "mapChildExprs") (EVar "go")) (EVar "e"))))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapDeclBodies") (EVar "go"))) (EVar "prog"))))
(DTypeSig false "punOfLoweredSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "punOfLoweredSet" ((PVar "records") (PCon "EHeadAnnot" (PCon "EApp" (PCon "EVar" (PVar "f")) (PCon "EListLit" (PVar "items"))) (PCon "TyApp" (PRec "TyCon" ((rf "tyConName" (PVar "name"))) false) (PCon "TyVar" (PLit (LString "_a")))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EApp (EVar "preludeQualified") (ELit (LString "fromEntries")))) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "records"))) (EBinOp ">" (EApp (EVar "listLen") (EVar "items")) (ELit (LInt 0)))) (EApp (EApp (EVar "allList") (EVar "isVarExpr")) (EVar "items"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "name")) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "punField")) (EVar "items")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "punOfLoweredSet" (PWild PWild) (EVar "None"))
(DTypeSig false "lowerLiteralsAndDo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "lowerLiteralsAndDo" ((PVar "records")) (ELetGroup ((lgb "go" (clause ((PVar "e")) (EApp (EVar "rewriteDo") (EApp (EVar "lowerContainerLiterals") (EApp (EApp (EVar "mapChildExprs") (EVar "go")) (EApp (EApp (EVar "rewriteRecordPun") (EVar "records")) (EVar "e")))))))) (EVar "go")))
(DTypeSig false "lowerContainerLiterals" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "lowerContainerLiterals" ((PCon "EMapLit" (PVar "name") (PVar "kvs"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "fromEntries")))) (EApp (EVar "EListLit") (EApp (EApp (EMethodRef "map") (EVar "kvToTuple")) (EVar "kvs"))))) (EApp (EApp (EVar "pinType") (EVar "name")) (EListLit (EApp (EVar "TyVar") (ELit (LString "_k"))) (EApp (EVar "TyVar") (ELit (LString "_v")))))))
(DFunDef false "lowerContainerLiterals" ((PCon "ESetLit" (PVar "name") (PVar "items"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "EApp") (EApp (EVar "preludeRef") (ELit (LString "fromEntries")))) (EApp (EVar "EListLit") (EVar "items")))) (EApp (EApp (EVar "pinType") (EVar "name")) (EListLit (EApp (EVar "TyVar") (ELit (LString "_a")))))))
(DFunDef false "lowerContainerLiterals" ((PVar "e")) (EVar "e"))
(DTypeSig false "kvToTuple" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "kvToTuple" ((PTuple (PVar "k") (PVar "v"))) (EBlock (DoLet false false (PVar "pair") (EApp (EVar "ETuple") (EListLit (EVar "k") (EVar "v")))) (DoExpr (EApp (EApp (EVar "locatedAt") (EApp (EVar "exprSpanLoc") (EVar "pair"))) (EVar "pair")))))
(DTypeSig false "pinType" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "pinType" ((PVar "name") (PVar "args")) (EApp (EApp (EVar "pinTypeGo") (EApp (EApp (EVar "tyConUnresolved") (EVar "name")) (EVar "None"))) (EVar "args")))
(DTypeSig false "pinTypeGo" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "pinTypeGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "pinTypeGo" ((PVar "acc") (PCons (PVar "t") (PVar "ts"))) (EApp (EApp (EVar "pinTypeGo") (EApp (EApp (EVar "TyApp") (EVar "acc")) (EVar "t"))) (EVar "ts")))
(DTypeSig true "moduleAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleAliases" ((PList)) (EListLit))
(DFunDef false "moduleAliases" ((PCons (PCon "DUse" PWild (PCon "UseAlias" PWild (PVar "a")) PWild) (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "moduleAliases") (EVar "rest"))))
(DFunDef false "moduleAliases" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "moduleAliases") (EListLit (EVar "d"))) (EApp (EVar "moduleAliases") (EVar "rest"))))
(DFunDef false "moduleAliases" ((PCons PWild (PVar "rest"))) (EApp (EVar "moduleAliases") (EVar "rest")))
(DTypeSig true "qualifyAliasRefsWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "qualifyAliasRefsWith" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "qualifyAliasRefsWith" ((PVar "aliases") (PVar "prog")) (EApp (EApp (EVar "mapProg") (EApp (EVar "rewriteAliasQual") (EVar "aliases"))) (EVar "prog")))
(DTypeSig false "qualifyAliasRefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "qualifyAliasRefs" ((PVar "prog")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "bindUsedQualifiers") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "qualifyAliasRefsWith") (EApp (EVar "moduleAliases") (EVar "bound"))) (EVar "bound")))))
(DTypeSig false "rewriteAliasQual" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "rewriteAliasQual" ((PVar "aliases") (PAs "e" (PCon "EFieldAccess" (PVar "head") (PVar "f") PWild))) (EMatch (EApp (EVar "stripLocE") (EVar "head")) (arm (PCon "EVar" (PVar "a")) () (EIf (EApp (EApp (EVar "contains") (EVar "a")) (EVar "aliases")) (EApp (EApp (EApp (EVar "qualifiedAt") (EVar "head")) (EVar "f")) (EApp (EVar "EVar") (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "f")))) (EVar "e"))) (arm PWild () (EVar "e"))))
(DFunDef false "rewriteAliasQual" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "qualifiedAt" (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "qualifiedAt" ((PCon "ELoc" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) PWild) (PVar "member") (PVar "e")) (EApp (EApp (EVar "ELoc") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EBinOp "+" (EBinOp "+" (EVar "ec") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "member"))))) (EVar "e")))
(DFunDef false "qualifiedAt" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig true "desugar" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "desugar" ((PVar "prog")) (EApp (EApp (EApp (EVar "desugarStamped") (ELit (LString ""))) (ELit (LString ""))) (EVar "prog")))
(DTypeSig true "desugarPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "desugarPrelude" ((PVar "prog")) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "preludeModuleId")) (ELit (LString ""))) (EVar "prog")))
(DTypeSig true "desugarIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "desugarIn" ((PVar "mid") (PVar "prog")) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (EVar "mid")) (EVar "prog")))
(DTypeSig true "desugarStamped" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugarStamped" ((PVar "mid") (PVar "stamp") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "desugar")))) (DoLet false false (PVar "expanded") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EMethodRef "map") (EVar "unwrapAttributes")) (EVar "prog")) (EVar "qualifyAliasRefs")) (EVar "mergeIfaceDefaults")) (EApp (EVar "concatMapDecl") (EVar "expandDecl")))) (DoLet false false (PVar "literals") (EApp (EVar "lowerLiteralsAndDo") (EApp (EVar "collectRecordNames") (EVar "expanded")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapDeclBodies") (EVar "literals"))) (EVar "expanded")) (EApp (EMethodRef "map") (EApp (EVar "mapDeclBodies") (EVar "lowerSugar")))) (EApp (EVar "scopePreludeRefs") (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")))) (EApp (EVar "stampBinderIds") (EVar "stamp"))) (EApp (EMethodRef "map") (EVar "renameSentinelExtern"))))))
(DTypeSig false "unwrapAttributes" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "unwrapAttributes" ((PAs "d" (PCon "DAttrib" PWild PWild))) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "bareDecl") (EVar "d"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "isNoInline")) (EApp (EVar "declAttrs") (EVar "d"))) (EApp (EVar "isFunctionDecl") (EVar "bare"))) (EApp (EApp (EVar "DAttrib") (EListLit (EVar "AttrNoInline"))) (EVar "bare")) (EVar "bare")))))
(DFunDef false "unwrapAttributes" ((PVar "d")) (EVar "d"))
(DTypeSig false "isNoInline" (TyFun (TyCon "Attr") (TyCon "Bool")))
(DFunDef false "isNoInline" ((PCon "AttrNoInline")) (EVar "True"))
(DFunDef false "isNoInline" (PWild) (EVar "False"))
(DTypeSig false "isFunctionDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isFunctionDecl" ((PCon "DTypeSig" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isFunctionDecl" ((PCon "DFunDef" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isFunctionDecl" (PWild) (EVar "False"))
(DTypeSig false "renameSentinelExtern" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "renameSentinelExtern" ((PCon "DExtern" (PVar "d"))) (EApp (EVar "DExtern") (ERecordUpdate (EVar "d") ((fa "edName" (EApp (EVar "sentinelExternName") (EFieldAccess (EVar "d") "edName")))))))
(DFunDef false "renameSentinelExtern" ((PVar "d")) (EVar "d"))
(DTypeSig false "scopePreludeRefs" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "scopePreludeRefs" ((PCon "True") (PVar "prog")) (EApp (EApp (EVar "mapProg") (EVar "barePreludeRef")) (EVar "prog")))
(DFunDef false "scopePreludeRefs" ((PCon "False") (PVar "prog")) (EIf (EApp (EApp (EDictApp "any") (EVar "declHasPreludeRef")) (EVar "prog")) (EBinOp "::" (EVar "preludeAliasDecl") (EVar "prog")) (EVar "prog")))
(DTypeSig false "preludeAliasDecl" (TyCon "Decl"))
(DFunDef false "preludeAliasDecl" () (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseAlias") (EListLit (ELit (LString "core")))) (EVar "preludeAlias"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<desugar:core>"))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1)))))
(DTypeSig false "barePreludeRef" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "barePreludeRef" ((PAs "e" (PCon "EVar" (PVar "n")))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "preludePrefix")) (EVar "n")) (arm (PCon "Some" (PVar "bare")) () (EApp (EVar "EVar") (EVar "bare"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "barePreludeRef" ((PVar "e")) (EVar "e"))
(DTypeSig false "declHasPreludeRef" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declHasPreludeRef" ((PVar "d")) (EApp (EApp (EDictApp "any") (ELam ((PCon "DeclBody" PWild (PVar "e"))) (EApp (EVar "hasPreludeRef") (EVar "e")))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "hasPreludeRef" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hasPreludeRef" ((PCon "EVar" (PVar "n"))) (EApp (EApp (EVar "startsWith") (EVar "preludePrefix")) (EVar "n")))
(DFunDef false "hasPreludeRef" ((PVar "e")) (EApp (EApp (EDictApp "any") (EVar "hasPreludeRef")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "preludePrefix" (TyCon "String"))
(DFunDef false "preludePrefix" () (EApp (EVar "preludeQualified") (ELit (LString ""))))
(DTypeSig false "binderOrdinalRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "binderOrdinalRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "freshBinderId" (TyFun (TyCon "String") (TyCon "BinderId")))
(DFunDef false "freshBinderId" ((PVar "mid")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "binderOrdinalRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binderOrdinalRef")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "BinderId") (EVar "mid")) (EVar "n")))))
(DTypeSig true "reserveBinderOrdinals" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "reserveBinderOrdinals" ((PVar "n")) (EBlock (DoLet false false (PVar "first") (EUnOp "!" (EVar "binderOrdinalRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binderOrdinalRef")) (EBinOp "+" (EVar "first") (EVar "n")))) (DoExpr (EVar "first"))))
(DTypeSig false "stampBinderIds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "stampBinderIds" ((PVar "mid") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampDecl") (EVar "mid"))) (EVar "prog")))
(DTypeSig false "stampDecl" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "e"))) (EVar "site")) (EApp (EVar "freshBinderId") (EVar "mid"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampLetBind") (EVar "mid"))) (EVar "binds"))))
(DFunDef false "stampDecl" ((PVar "mid") (PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "stampIfaceMethod") (EVar "mid"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "mid") (PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "stampImplMethod") (EVar "mid"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPropParam") (EVar "mid"))) (EVar "params"))) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "mid") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDecl") (EVar "mid")) (EVar "d"))))
(DFunDef false "stampDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "stampPropParam" (TyFun (TyCon "String") (TyFun (TyCon "PropParam") (TyCon "PropParam"))))
(DFunDef false "stampPropParam" ((PVar "mid") (PCon "PropParam" (PVar "x") (PVar "l") PWild (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "PropParam") (EVar "x")) (EVar "l")) (EApp (EVar "freshBinderId") (EVar "mid"))) (EVar "ty")))
(DTypeSig false "stampIfaceMethod" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "stampIfaceMethod" (PWild (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "stampIfaceMethod" ((PVar "mid") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "cs"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampFunClause") (EVar "mid"))) (EVar "cs"))))) (EVar "mloc")))
(DTypeSig false "stampImplMethod" (TyFun (TyCon "String") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod"))))
(DFunDef false "stampImplMethod" ((PVar "mid") (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "e"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "e"))))
(DTypeSig false "stampExpr" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampExpr" ((PVar "mid") (PVar "e")) (EApp (EApp (EVar "mapExpr") (EApp (EVar "stampNode") (EVar "mid"))) (EVar "e")))
(DTypeSig false "stampNode" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "ELam" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "ELam") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EVar "b")))
(DFunDef false "stampNode" ((PVar "mid") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e1")) (EVar "e2")))
(DFunDef false "stampNode" ((PVar "mid") (PCon "ELetGroup" (PVar "bs") (PVar "e2"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampLetBindHead") (EVar "mid"))) (EVar "bs"))) (EVar "e2")))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EVar "e0")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampArm") (EVar "mid"))) (EVar "arms"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampGuardArm") (EVar "mid"))) (EVar "arms"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampStmt") (EVar "mid"))) (EVar "stmts"))))
(DFunDef false "stampNode" ((PVar "mid") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampStmt") (EVar "mid"))) (EVar "stmts"))))
(DFunDef false "stampNode" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "stampLetBind" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampLetBind" ((PVar "mid") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild)) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampFunClause") (EVar "mid"))) (EVar "clauses"))) (EVar "site")) (EApp (EVar "freshBinderId") (EVar "mid"))))
(DTypeSig false "stampFunClause" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "stampFunClause" ((PVar "mid") (PCon "FunClause" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "FunClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EApp (EApp (EVar "stampExpr") (EVar "mid")) (EVar "b"))))
(DTypeSig false "stampLetBindHead" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampLetBindHead" ((PVar "mid") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild)) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "b")) () (EApp (EApp (EVar "FunClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "mid"))) (EVar "ps"))) (EVar "b")))))) (EVar "clauses"))) (EVar "site")) (EApp (EVar "freshBinderId") (EVar "mid"))))
(DTypeSig false "stampArm" (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyCon "Arm"))))
(DFunDef false "stampArm" ((PVar "mid") (PCon "Arm" (PVar "p") (PVar "gs") (PVar "b"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampGuard") (EVar "mid"))) (EVar "gs"))) (EVar "b")))
(DTypeSig false "stampGuardArm" (TyFun (TyCon "String") (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))
(DFunDef false "stampGuardArm" ((PVar "mid") (PCon "GuardArm" (PVar "gs") (PVar "b"))) (EApp (EApp (EVar "GuardArm") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampGuard") (EVar "mid"))) (EVar "gs"))) (EVar "b")))
(DTypeSig false "stampGuard" (TyFun (TyCon "String") (TyFun (TyCon "Guard") (TyCon "Guard"))))
(DFunDef false "stampGuard" ((PVar "mid") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e")))
(DFunDef false "stampGuard" (PWild (PVar "g")) (EVar "g"))
(DTypeSig false "stampStmt" (TyFun (TyCon "String") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "stampStmt" ((PVar "mid") (PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "DoBind") (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e")))
(DFunDef false "stampStmt" ((PVar "mid") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "stampPat") (EVar "mid")) (EVar "p"))) (EVar "e")) (EVar "site")))
(DFunDef false "stampStmt" (PWild (PVar "s")) (EVar "s"))
(DTypeSig false "stampPat" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "stampPat" ((PVar "mid") (PVar "p")) (EApp (EApp (EVar "stampPatBy") (ELam (PWild) (EApp (EVar "freshBinderId") (EVar "mid")))) (EVar "p")))
(DTypeSig false "stampPatBy" (TyFun (TyFun (TyCon "String") (TyCon "BinderId")) (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PVar" (PVar "x") (PVar "l") PWild)) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EApp (EVar "mint") (EVar "x"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EApp (EVar "mint") (EVar "x"))) (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPatBy") (EVar "mint"))) (EVar "ps"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "h"))) (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "t"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPatBy") (EVar "mint"))) (EVar "ps"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPatBy") (EVar "mint"))) (EVar "ps"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PRec" (PVar "n") (PVar "org") (PVar "fields") (PVar "isOpen"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampRecFieldBy") (EVar "mint"))) (EVar "fields"))) (EVar "isOpen")))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "POr" (PCons (PVar "p") (PVar "ps")))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))) (DoLet false false (PVar "shared") (EApp (EVar "patBinderIds") (EVar "first"))) (DoExpr (EApp (EVar "POr") (EBinOp "::" (EVar "first") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPatBy") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "sharedBinderId") (EVar "mint")) (EVar "shared")) (EVar "x"))))) (EVar "ps")))))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PLoc" (PVar "l") (PVar "p"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))))
(DFunDef false "stampPatBy" ((PVar "mint") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p"))) (EVar "t")))
(DFunDef false "stampPatBy" (PWild (PAs "p" (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList))))) (EVar "p"))
(DTypeSig false "sharedBinderId" (TyFun (TyFun (TyCon "String") (TyCon "BinderId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "sharedBinderId" ((PVar "mint") (PVar "shared") (PVar "x")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "x")) (EVar "shared")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EApp (EVar "mint") (EVar "x")))))
(DTypeSig false "patBinderIds" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "patBinderIds" ((PCon "PVar" (PVar "x") PWild (PVar "b"))) (EListLit (ETuple (EVar "x") (EVar "b"))))
(DFunDef false "patBinderIds" ((PCon "PAs" (PVar "x") PWild (PVar "b") (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EVar "b")) (EApp (EVar "patBinderIds") (EVar "p"))))
(DFunDef false "patBinderIds" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patBinderIds")) (EVar "ps")))
(DFunDef false "patBinderIds" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EVar "patBinderIds") (EVar "h")) (EApp (EVar "patBinderIds") (EVar "t"))))
(DFunDef false "patBinderIds" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patBinderIds")) (EVar "ps")))
(DFunDef false "patBinderIds" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patBinderIds")) (EVar "ps")))
(DFunDef false "patBinderIds" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "recFieldBinderIds")) (EVar "fields")))
(DFunDef false "patBinderIds" ((PCon "POr" (PCons (PVar "p") PWild))) (EApp (EVar "patBinderIds") (EVar "p")))
(DFunDef false "patBinderIds" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patBinderIds") (EVar "p")))
(DFunDef false "patBinderIds" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList)))) (EListLit))
(DTypeSig false "recFieldBinderIds" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "recFieldBinderIds" ((PCon "RecPatField" (PVar "l") PWild (PVar "b") (PCon "None"))) (EListLit (ETuple (EVar "l") (EVar "b"))))
(DFunDef false "recFieldBinderIds" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patBinderIds") (EVar "p")))
(DTypeSig false "stampRecFieldBy" (TyFun (TyFun (TyCon "String") (TyCon "BinderId")) (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "stampRecFieldBy" ((PVar "mint") (PCon "RecPatField" (PVar "l") (PVar "loc") PWild (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "loc")) (EApp (EVar "mint") (EVar "l"))) (EVar "None")))
(DFunDef false "stampRecFieldBy" ((PVar "mint") (PCon "RecPatField" (PVar "l") (PVar "loc") PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "loc")) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EApp (EVar "stampPatBy") (EVar "mint")) (EVar "p")))))
