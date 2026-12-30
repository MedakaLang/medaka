# META
source_lines=648
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_origins.mdk - the origin stamp: each type, interface and
-- effect label a declaration writes gets the identity its module's scope answers,
-- and an alias-qualified spelling loses its alias.
--
-- An identity is taken where the name is written and travels with the tree.  An
-- interface's method types and an alias's body are elaborated under the scope of the
-- module that uses them, where the same spelling may name another declaration.

import string as S
import support.stage_count.{stageBump}
import frontend.ast.{
  NameRef(..), Ident(..), Ns(..), Ty(..), TyConOrigin(..), EffAtomTy(..),
  EffParamTy(..), KindAnn(..), mapTyInDecl, Constraint(..), Pat(..), Guard(..),
  Arm(..), DoStmt(..), InterpPart(..), GuardArm(..), Section(..), FunClause(..),
  LetBind(..), Expr(..), UsePath(..), MethodDefault(..), IfaceMethod(..),
  Super(..), Require(..), ImplMethod(..), Decl(..)
}
import support.util.{contains, anyList, splitOnChar}
import frontend.visibility.{useModId}
import frontend.name_scope.{fillPatNode, fillRecordNode}
import frontend.resolve_imports.{usePathsOf}
import frontend.resolve_stamp.{headOrigin}

-- ── the stamping walk ───────────────────────────────────────────────────────
-- `mapTyInDecl` (frontend/ast.mdk) is the total Ty-position rewrite; this supplies
-- the per-head decision.  Every Ty position of every decl is covered — signatures,
-- externs, `data` payloads, interface method sigs and defaults, impl heads and
-- `requires`, aliases, newtypes, prop params, and the `EAnnot`/`EHeadAnnot`
-- annotations inside bodies.  Each head, label and interface occurrence takes
-- the declaring module of what [answer] binds its spelling to in its namespace.
export
stampTyOrigins : ScopeAnswer -> List Decl -> List Decl
stampTyOrigins = stampTyOriginsWith (_ => None)

-- What a module's scope binds a spelling to in a namespace: the declaration, or
-- none when it binds nothing or two declarations (a reported resolve error).
-- The same alias as `types.tc_types.PreludeAnswer`: `frontend` may not import
-- `types`, so each side declares its own.
type ScopeAnswer = Ns -> String -> Option NameRef

-- `stampTyOrigins` with [reference], the declaration the module's scope binds a
-- spelling to, which an alias-qualified constructor the strip shortens keeps.
stampTyOriginsWith : (String -> Option NameRef) ->
  ScopeAnswer ->
  List Decl ->
  List Decl
stampTyOriginsWith reference answer decls =
  map (stampDeclTyOrigins (moduleAliasNames decls) answer reference) decls

-- The module aliases `decls` declares (`import m as A` → `"A"`), which is what
-- tells an alias-qualified type head (#2412) from an ordinary one.  Derived from
-- `decls` rather than taken as a parameter so this function's exported signature
-- — and typecheck's two extern-scheme call sites with it — stay as they were.
-- A decl list with no `import … as` yields `[]`, and `unqualAliasTyName` is then
-- the identity, so an alias-free module pays one walk of its own import list.
moduleAliasNames : List Decl -> List String
moduleAliasNames decls = flatMap aliasOfUsePath (usePathsOf decls)

aliasOfUsePath : UsePath -> List String
aliasOfUsePath (UseAlias _ a) = [a]
aliasOfUsePath _ = []

export
aliasModuleOf : UsePath -> List (String, String)
aliasModuleOf (path@(UseAlias _ a)) = [(a, useModId path)]
aliasModuleOf _ = []

-- One walk stamps both the type heads and the interface occurrences of a
-- declaration (`mapOriginsInDecl`), because each walk rebuilds the declaration.  The
-- alias strip (`unqualAliasDecl`) is a second walk: it rewrites constructor names in
-- expressions and patterns, which neither callback reaches.  It runs after the
-- stamp, and is the identity on a module with no `import ... as`.
stampDeclTyOrigins : List String ->
  ScopeAnswer ->
  (String -> Option NameRef) ->
  Decl ->
  Decl
stampDeclTyOrigins aliases answer reference d =
  unqualAliasDecl
    aliases
    answer
    reference
    (stampDeclKinds
      answer
      (mapOriginsInDecl
        (stampTyHead aliases answer)
        (fillIfaceOccOrigin answer)
        d))

-- An `Authority L` kind names an effect label exactly as a row atom does, and
-- acquires `L`'s declaring identity the same way (`stampEffAtoms`): on the
-- head's parameter kinds and on every constructor's existential binders.
stampDeclKinds : ScopeAnswer -> Decl -> Decl
stampDeclKinds answer (d@(DData { dataParamKinds, dataCtorBinders })) = DData { d |
  dataParamKinds = map (map (stampKind answer)) dataParamKinds,
  dataCtorBinders = map (stampBinders answer) dataCtorBinders,
}
stampDeclKinds answer (d@(DNewtype { newtypeParamKinds, newtypeCtorBinders })) = DNewtype { d |
  newtypeParamKinds = map (map (stampKind answer)) newtypeParamKinds,
  newtypeCtorBinders = stampBinders answer newtypeCtorBinders,
}
stampDeclKinds answer (d@(DTypeAlias { tyAliasParamKinds })) = DTypeAlias { d |
  tyAliasParamKinds = map (map (stampKind answer)) tyAliasParamKinds,
}
stampDeclKinds answer (d@(DInterface { typaramKinds, ... })) = DInterface { d |
  typaramKinds = map (map (stampKind answer)) typaramKinds,
}
stampDeclKinds answer (DAttrib attrs inner) =
  DAttrib attrs (stampDeclKinds answer inner)
stampDeclKinds _ (d@(DTypeSig _ _ _ _ | DExtern _ | DFunDef _ _ _ _ _ _ | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DImpl {} | DLetGroup _ _)) =
  d

stampBinders : ScopeAnswer -> List (String, KindAnn) -> List (String, KindAnn)
stampBinders answer binders =
  map (b => (fst b, stampKind answer (snd b))) binders

stampKind : ScopeAnswer -> KindAnn -> KindAnn
stampKind answer (KindAuthority l OriginUnresolved pat loc) =
  KindAuthority l (headOrigin (answer NsEffect) l OriginUnresolved) pat loc
stampKind answer (KindArrow a b) =
  KindArrow (stampKind answer a) (stampKind answer b)
stampKind _ k = k

-- Each `TyConOrigin` is listed, so that one added later is reported here as a missing
-- case.  The `TyConstrained` arm strips the alias of a `=>` predicate's interface
-- (#1287): `mapOriginsInTy` hands the node over with its constraint origins filled
-- in, so the name is shortened after its identity is known.
stampTyHead : List String -> ScopeAnswer -> Ty -> (Ty, Bool)
stampTyHead aliases answer (t@(TyCon { tyConName = n, tyConOrigin = o })) =
  match o
    OriginUnresolved =>
      match aliasStampHead aliases n (headOrigin (answer NsType) n o)
        Some (name, origin) =>
          (TyCon { t | tyConName = name, tyConOrigin = origin }, True)
        None => (t, False)
    OriginBuiltin => (t, False)
    OriginModule _ => (t, False)
-- The flag reads "may have been rewritten": every consumer OR-folds it, for which
-- over-reporting is safe and under-reporting is not.  An alias-free module takes
-- the arm above it and rebuilds nothing.
-- Effect atoms acquire the declaration identity of their label, once, under
-- the same first-write immunity as a type head.
stampTyHead _ answer (TyEffect atoms tail t) =
  let (atoms2, changed) = stampEffAtoms answer atoms
  (TyEffect atoms2 tail t, changed)
stampTyHead _ answer (TyRow atoms tail l) =
  let (atoms2, changed) = stampEffAtoms answer atoms
  (TyRow atoms2 tail l, changed)
stampTyHead _ answer (TyNamed n t (Some a)) = match stampEffAtoms answer [a]
  ([a2], changed) => (TyNamed n t (Some a2), changed)
  _ => (TyNamed n t (Some a), False)
stampTyHead _ answer (TyQual t ps l) =
  let ps2 = map (stampQualTerm answer) ps
  (TyQual t ps2 l, anyList isLabelledTerm ps)
stampTyHead [] _ (t@(TyConstrained _ _)) = (t, False)
stampTyHead aliases answer (TyConstrained cs t) =
  (TyConstrained (map (unqualConstraint (aliasCtx aliases answer)) cs) t, True)
stampTyHead _ _ t = (t, False)

-- A qualifier's labelled literal acquires its label's identity as an atom does.
stampQualTerm : ScopeAnswer -> EffParamTy -> EffParamTy
stampQualTerm answer (EPIn l OriginUnresolved s) =
  EPIn l (headOrigin (answer NsEffect) l OriginUnresolved) s
stampQualTerm _ p = p

isLabelledTerm : EffParamTy -> Bool
isLabelledTerm (EPIn _ _ _) = True
isLabelledTerm _ = False

stampEffAtoms : ScopeAnswer -> List EffAtomTy -> (List EffAtomTy, Bool)
stampEffAtoms _ [] = ([], False)
stampEffAtoms answer (a :: rest) =
  let (rest2, c) = stampEffAtoms answer rest
  match a.eatOrigin
    OriginUnresolved =>
      match headOrigin (answer NsEffect) a.eatLabel OriginUnresolved
        OriginUnresolved => (a :: rest2, c)
        o => (EffAtomTy { a | eatOrigin = o } :: rest2, True)
    _ => (a :: rest2, c)

-- `M.Map` → `Map` (#2412).  The name and the identity move together, or neither
-- moves.  Together, because typecheck reads a type's identity straight off the
-- pair it is handed — `fromAstTypeE` mints `tconFrom o n` with no scope lookup of
-- its own — so a head left spelled `M.Map` would be a DIFFERENT type from the
-- `Map` an `import map.{Map}` denotes even carrying the same origin.  That is also
-- why the strip lives here and not in desugar, where the value-side rewrite
-- (`rewriteAliasQual`) sits: before this walk there is no module identity to pair
-- the shortened name with.  Neither, because an unattributed prefix is a name this
-- pass could not verify: the flat (module-graph-less) drivers attribute no import
-- at all (`stampTyOrigins` passes no `reference`), and rewriting there would silently
-- answer a question they cannot ask.  `checkType` reports the unknown name, spelled as the
-- author wrote it, from its own walk over the pre-stamp decls.
--
-- The head's new name and identity, or nothing where the scope gave it no
-- identity: only an unresolved origin is filled in, and never with another
-- unresolved one.
aliasStampHead : List String ->
  String ->
  TyConOrigin ->
  Option (String, TyConOrigin)
aliasStampHead _ _ OriginUnresolved = None
aliasStampHead aliases n o = Some (unqualAliasTyName aliases n, o)

-- A head whose prefix is not an alias of THIS module, and a head with no prefix,
-- are both returned unchanged.
unqualAliasTyName : List String -> String -> String
unqualAliasTyName aliases n = match splitOnChar '.' n
  [a, base] if contains a aliases => base
  _ => n

-- ── #1287: the alias strip for CONSTRUCTORS and INTERFACES ──────────────────
-- `D.Leaf` → `Leaf`, `impl D.Speak` → `impl Speak`.  The constructor/interface
-- peer of `aliasStampHead`, in the same walk and for the same reason: this is the
-- first point at which a module identity exists to check a prefix against.  The
-- name is shortened here because a declaration has one name: the occurrence keeps
-- the declared spelling beside the declaring module, and no later stage sees the
-- importer's prefix.
--
-- A pattern or record head the strip may shorten takes its declaring module
-- first, from the spelling written (`fillPatNode`, `fillRecordNode`): the bare
-- spelling is bound by no import of the alias alone, and may name another
-- declaration.  The term stamp fills the heads of a module with no alias.
--
-- It runs after the origin stamping, not before.  An interface occurrence
-- acquires identity from `answer` under the name the author wrote
-- (`answer NsIface "D.Speak"`).  Shortening first would leave `fillIfaceOccOrigin`
-- looking up a bare `Speak` that an alias deliberately does not bind, and every
-- alias-qualified `impl` would reach typecheck unattributed.
--
-- The strip is guarded, and the guard is the point.  A prefix that is an alias
-- of THIS module is not enough: the module's scope must also bind the dotted
-- spelling to a declaration of the namespace being stripped.  Unguarded,
-- `D.Nope` — which that module does not export — becomes a bare `Nope` that some
-- other import may well bind, and the program is accepted at exit 0.  That is the
-- failure mode `aliasStampHead` guards against on the type side.
unqualAliasDecl : List String ->
  ScopeAnswer ->
  (String -> Option NameRef) ->
  Decl ->
  Decl
unqualAliasDecl [] _ _ d = d
unqualAliasDecl aliases answer reference d =
  unqualDecl { aliasCtx aliases answer | acReference = reference } d

-- The aliases this module declares, what the module's scope binds a spelling to
-- in a namespace and the declaration it binds a constructor spelling to,
-- threaded as one value so the walk below carries one parameter instead of three.
-- A context with no reference answers none.
data AliasCtx = AliasCtx {
  acAliases : List String,
  acAnswer : ScopeAnswer,
  acReference : String -> Option NameRef,
}

aliasCtx : List String -> ScopeAnswer -> AliasCtx
aliasCtx aliases answer = AliasCtx {
  acAliases = aliases,
  acAnswer = answer,
  acReference = _ => None,
}

-- A constructor-only position: `EVar`/`PCon`.  A qualified VALUE (`A.f`) is
-- bound to a value, never to a constructor, so it passes through untouched.
unqualCtor : AliasCtx -> String -> String
unqualCtor = unqualIfExported (n answer => bindsIn NsCtor answer n)

-- A constructor occurrence the strip shortens, `A.C` to `C`, is stamped with the
-- declaration the scope binds the WRITTEN spelling to: the shortened spelling is
-- bound by no import of the alias alone, and may name another declaration.
unqualCtorOcc : AliasCtx -> String -> Expr
unqualCtorOcc ctx n =
  let base = unqualCtor ctx n
  if base == n then
    EVar n
  else match ctx.acReference n
    Some r => ERef base r
    None => EVar base

-- A record head names a constructor (`ctorOccurrenceErrs`), a map or set literal
-- head a type.
unqualHead : AliasCtx -> String -> String
unqualHead = unqualIfExported (n answer =>
  bindsIn NsCtor answer n || bindsIn NsType answer n)

unqualIfaceName : AliasCtx -> String -> String
unqualIfaceName = unqualIfExported (n answer => bindsIn NsIface answer n)

-- Whether [answer] binds [n] to a declaration OF [ns]: a constructor spelling
-- the scope reads as a value (`B.length`) binds no constructor.
bindsIn : Ns -> ScopeAnswer -> String -> Bool
bindsIn ns answer n = match answer ns n
  Some (Global (Ident found _ _)) => found == ns
  _ => False

-- Shorten only a two-segment name whose prefix is one of THIS module's aliases,
-- and only when the caller's namespace test says the scope binds it there.
unqualIfExported : (String -> ScopeAnswer -> Bool) ->
  AliasCtx ->
  String ->
  String
unqualIfExported exported ctx n = match S.indexOf "." n
  Some at if contains (S.take at n) ctx.acAliases && exported n ctx.acAnswer =>
    let base = S.drop (at + 1) n
    if S.contains "." base then n else base
  _ => n

-- Record update on the `s@`/`r@`/`c@` binding, never re-construction: these
-- three carriers have just had an origin stamped into them, and a rebuild from
-- projected fields would reset it — the immunity rule then makes that permanent.
unqualSuper : AliasCtx -> Super -> Super
unqualSuper ctx (s@(Super { superHead = n })) =
  Super { s | superHead = unqualIfaceName ctx n }

unqualRequire : AliasCtx -> Require -> Require
unqualRequire ctx (r@(Require { requireHead = n })) =
  Require { r | requireHead = unqualIfaceName ctx n }

unqualConstraint : AliasCtx -> Constraint -> Constraint
unqualConstraint ctx (c@(Constraint { constraintHead = n })) =
  Constraint { c | constraintHead = unqualIfaceName ctx n }

-- ── the decl / expr / pat walk ──────────────────────────────────────────────
-- The fallthrough arm covers the decls that carry neither an expression, a
-- pattern nor an interface name: `DTypeSig`, `DExtern`, `DData`, `DUse`,
-- `DEffect`, `DTypeAlias`, `DNewtype`.  Their `Ty` positions — constraints
-- included — are rewritten by `stampTyHead`'s own walk, not here.
unqualDecl : AliasCtx -> Decl -> Decl
unqualDecl ctx (DFunDef p n pats body site bid) =
  DFunDef p n (map (unqualPat ctx) pats) (unqualExpr ctx body) site bid
unqualDecl ctx (DProp p n params loc body) =
  DProp p n params loc (unqualExpr ctx body)
unqualDecl ctx (DTest p n loc body) = DTest p n loc (unqualExpr ctx body)
unqualDecl ctx (DLetGroup p binds) = DLetGroup p (map (unqualLetBind ctx) binds)
unqualDecl ctx (d@(DInterface { supers, methods, ... })) = DInterface { d |
  supers = map (unqualSuper ctx) supers,
  methods = map (unqualIfaceMethod ctx) methods,
}
unqualDecl ctx (d@(DImpl { iface = n, reqs, methods, ... })) = DImpl { d |
  iface = unqualIfaceName ctx n,
  reqs = map (unqualRequire ctx) reqs,
  methods = map (unqualImplMethod ctx) methods,
}
unqualDecl ctx (DAttrib attrs inner) = DAttrib attrs (unqualDecl ctx inner)
unqualDecl _ (d@(DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DTypeAlias {} | DNewtype {})) =
  d

unqualIfaceMethod : AliasCtx -> IfaceMethod -> IfaceMethod
unqualIfaceMethod _ (IfaceMethod nm ty None mloc) = IfaceMethod nm ty None mloc
unqualIfaceMethod ctx (IfaceMethod nm ty (Some (MethodDefault clauses)) mloc) =
  IfaceMethod nm ty (Some (MethodDefault (map (unqualClause ctx) clauses))) mloc

unqualImplMethod : AliasCtx -> ImplMethod -> ImplMethod
unqualImplMethod ctx (ImplMethod nm pats body) =
  ImplMethod nm (map (unqualPat ctx) pats) (unqualExpr ctx body)

-- A head is filled from the spelling written, then shortened.
unqualPat : AliasCtx -> Pat -> Pat
unqualPat ctx p =
  unqualPatHead ctx (fillPatNode (headOrigin ctx.acReference) (unqualPat ctx) p)

unqualPatHead : AliasCtx -> Pat -> Pat
unqualPatHead ctx (PCon c o ps) = PCon (unqualCtor ctx c) o ps
unqualPatHead ctx (PRec c o fs rest) = PRec (unqualHead ctx c) o fs rest
unqualPatHead _ p = p

unqualExpr : AliasCtx -> Expr -> Expr
unqualExpr _ (ELit l) = ELit l
unqualExpr _ (ENumLit n d lx) = ENumLit n d lx
unqualExpr _ (EWideLit hi lo d lx) = EWideLit hi lo d lx
unqualExpr _ (EMethodRef m) = EMethodRef m
unqualExpr _ (EDictApp d) = EDictApp d
unqualExpr _ (EMethodAt name r ev) = EMethodAt name r ev
unqualExpr _ (EDictAt name r ev) = EDictAt name r ev
unqualExpr ctx (EVarAt n a) = EVarAt (unqualCtor ctx n) a
unqualExpr ctx (ERef n r) = ERef (unqualCtor ctx n) r
unqualExpr ctx (EVar n) = unqualCtorOcc ctx n
unqualExpr ctx (EApp f x) = EApp (unqualExpr ctx f) (unqualExpr ctx x)
unqualExpr ctx (ELam pats body) =
  ELam (map (unqualPat ctx) pats) (unqualExpr ctx body)
unqualExpr ctx (ELet m r p e1 e2) =
  ELet m r (unqualPat ctx p) (unqualExpr ctx e1) (unqualExpr ctx e2)
unqualExpr ctx (ELetGroup binds body) =
  ELetGroup (map (unqualLetBind ctx) binds) (unqualExpr ctx body)
unqualExpr ctx (EMatch e0 arms) =
  EMatch (unqualExpr ctx e0) (map (unqualArm ctx) arms)
unqualExpr ctx (EIf c t el) =
  EIf (unqualExpr ctx c) (unqualExpr ctx t) (unqualExpr ctx el)
unqualExpr ctx (EBinOp op a b r) =
  EBinOp op (unqualExpr ctx a) (unqualExpr ctx b) r
unqualExpr ctx (EUnOp op a r) = EUnOp op (unqualExpr ctx a) r
unqualExpr ctx (EInfix op a b) = EInfix op (unqualExpr ctx a) (unqualExpr ctx b)
unqualExpr ctx (EFieldAccess e0 f r) = EFieldAccess (unqualExpr ctx e0) f r
unqualExpr ctx (ETuple es) = ETuple (map (unqualExpr ctx) es)
unqualExpr ctx (EListLit es) = EListLit (map (unqualExpr ctx) es)
unqualExpr ctx (EArrayLit es) = EArrayLit (map (unqualExpr ctx) es)
unqualExpr ctx (ERangeList lo hi incl) =
  ERangeList (unqualExpr ctx lo) (unqualExpr ctx hi) incl
unqualExpr ctx (ERangeArray lo hi incl) =
  ERangeArray (unqualExpr ctx lo) (unqualExpr ctx hi) incl
unqualExpr ctx (ESlice e0 lo hi incl) =
  ESlice (unqualExpr ctx e0) (unqualExpr ctx lo) (unqualExpr ctx hi) incl
unqualExpr ctx (EIndex e0 i) = EIndex (unqualExpr ctx e0) (unqualExpr ctx i)
unqualExpr ctx (EAnnot e0 t) = EAnnot (unqualExpr ctx e0) t
unqualExpr ctx (EHeadAnnot e0 t) = EHeadAnnot (unqualExpr ctx e0) t
unqualExpr ctx (EBlock stmts) = EBlock (unqualStmts ctx stmts)
unqualExpr ctx (EDo d stmts) = EDo d (unqualStmts ctx stmts)
unqualExpr ctx (EStringInterp parts) =
  EStringInterp (map (unqualInterp ctx) parts)
unqualExpr ctx (EGuards arms) = EGuards (map (unqualGuardArm ctx) arms)
unqualExpr ctx (e@(ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _)) =
  unqualRecordHead
    ctx
    (fillRecordNode (headOrigin ctx.acReference) (unqualExpr ctx) e)
unqualExpr ctx (EMapLit n kvs) =
  EMapLit (unqualHead ctx n) (map (unqualKv ctx) kvs)
unqualExpr ctx (ESetLit n es) =
  ESetLit (unqualHead ctx n) (map (unqualExpr ctx) es)
unqualExpr ctx (EAsPat x e0) = EAsPat x (unqualExpr ctx e0)
unqualExpr ctx (EOrPat es) = EOrPat (map (unqualExpr ctx) es)
unqualExpr ctx (ESection s) = ESection (unqualSection ctx s)
unqualExpr ctx (ELoc l e) = ELoc l (unqualExpr ctx e)
unqualExpr ctx (EDoOrigin l e) = EDoOrigin l (unqualExpr ctx e)

unqualLetBind : AliasCtx -> LetBind -> LetBind
unqualLetBind ctx (LetBind name clauses site bid) =
  LetBind name (map (unqualClause ctx) clauses) site bid

unqualClause : AliasCtx -> FunClause -> FunClause
unqualClause ctx (FunClause pats body) =
  FunClause (map (unqualPat ctx) pats) (unqualExpr ctx body)

unqualArm : AliasCtx -> Arm -> Arm
unqualArm ctx (Arm pat gs body) =
  Arm (unqualPat ctx pat) (map (unqualGuard ctx) gs) (unqualExpr ctx body)

unqualGuard : AliasCtx -> Guard -> Guard
unqualGuard ctx (GBool e) = GBool (unqualExpr ctx e)
unqualGuard ctx (GBind p e) = GBind (unqualPat ctx p) (unqualExpr ctx e)

unqualGuardArm : AliasCtx -> GuardArm -> GuardArm
unqualGuardArm ctx (GuardArm gs body) =
  GuardArm (map (unqualGuard ctx) gs) (unqualExpr ctx body)

unqualStmts : AliasCtx -> List DoStmt -> List DoStmt
unqualStmts ctx stmts = map (unqualStmt ctx) stmts

unqualStmt : AliasCtx -> DoStmt -> DoStmt
unqualStmt ctx (DoExpr e) = DoExpr (unqualExpr ctx e)
unqualStmt ctx (DoBind p e) = DoBind (unqualPat ctx p) (unqualExpr ctx e)
unqualStmt ctx (DoLet m r p e site) =
  DoLet m r (unqualPat ctx p) (unqualExpr ctx e) site
unqualStmt ctx (DoAssign x e) = DoAssign x (unqualExpr ctx e)

unqualInterp : AliasCtx -> InterpPart -> InterpPart
unqualInterp _ (InterpStr s) = InterpStr s
unqualInterp ctx (InterpExpr e) = InterpExpr (unqualExpr ctx e)

-- A record head is filled from the spelling written, then shortened.
unqualRecordHead : AliasCtx -> Expr -> Expr
unqualRecordHead ctx (ERecordCreate n o fs) =
  ERecordCreate (unqualHead ctx n) o fs
unqualRecordHead ctx (EVariantUpdate n o e fs) =
  EVariantUpdate (unqualHead ctx n) o e fs
unqualRecordHead _ e = e

unqualKv : AliasCtx -> (Expr, Expr) -> (Expr, Expr)
unqualKv ctx (k, v) = (unqualExpr ctx k, unqualExpr ctx v)

unqualSection : AliasCtx -> Section -> Section
unqualSection _ (SecBare op at) = SecBare op at
unqualSection ctx (SecRight op e at) = SecRight op (unqualExpr ctx e) at
unqualSection ctx (SecLeft e op at) = SecLeft (unqualExpr ctx e) op at

-- ── declarations ──────────────────────────────────────────────────────────
-- `DData`, `DNewtype`, `DTypeAlias`, `DInterface` and `DEffect` each carry the module
-- they were written in.  The typechecker mints the head type of a user data type from
-- its declaration alone, and reads the identity of an interface from its
-- `DInterface`, so a declaration with no origin gives neither one.
--
-- The origin is written here, where the module id is a fact.  The typechecker
-- registers other modules' declarations beside the module's own, so a "current
-- module" read there would attribute an imported type to its importer.
--
-- A driver with no module graph has no id for the user's declarations and does not
-- call this function.  An invented id would be permanent, since `fillDeclOrigin`
-- never replaces one, and could contradict the id a graph driver gives the same
-- file in the same process.
export
stampDeclOrigins : String -> List Decl -> List Decl
stampDeclOrigins mid decls = map (stampDeclOrigin mid) decls

-- Each arm updates the declaration it matched, so a field it does not name keeps its
-- value.  `DAttrib` wraps the declaration an attribute annotates, which is stamped
-- like any other.
stampDeclOrigin : String -> Decl -> Decl
stampDeclOrigin mid (d@(DData { dataOrigin = o })) =
  DData { d | dataOrigin = fillDeclOrigin mid o }
stampDeclOrigin mid (d@(DNewtype { newtypeOrigin = o })) =
  DNewtype { d | newtypeOrigin = fillDeclOrigin mid o }
stampDeclOrigin mid (d@(DTypeAlias { tyAliasOrigin = o })) =
  DTypeAlias { d | tyAliasOrigin = fillDeclOrigin mid o }
stampDeclOrigin mid (d@(DInterface { ifaceOrigin = o })) =
  DInterface { d | ifaceOrigin = fillDeclOrigin mid o }
stampDeclOrigin mid (DEffect pub n dom axes o l) =
  DEffect pub n dom axes (fillDeclOrigin mid o) l
stampDeclOrigin mid (DAttrib attrs d) = DAttrib attrs (stampDeclOrigin mid d)
stampDeclOrigin _ (d@(DTypeSig _ _ _ _ | DExtern _ | DFunDef _ _ _ _ _ _ | DUse _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DImpl {} | DLetGroup _ _)) =
  d

-- Fills an unresolved origin only, so a declaration that carries an identity keeps
-- it however often a driver runs the stamp.
--
-- An empty module id is refused: `""` is no identity
-- (docs/spec/DICT-SEMANTICS.md §8 I6.3), and two modules stamped with it would
-- compare equal.  Each `TyConOrigin` is listed so that one added later is reported
-- here as a missing case; a builtin head has no declaration, so `OriginBuiltin`
-- does not reach this function.
fillDeclOrigin : String -> TyConOrigin -> TyConOrigin
fillDeclOrigin mid OriginUnresolved =
  if mid == "" then OriginUnresolved else OriginModule mid
fillDeclOrigin _ OriginBuiltin = OriginBuiltin
fillDeclOrigin _ (o@(OriginModule _)) = o

-- ── interface occurrences ─────────────────────────────────────────────────
-- Types and interfaces are separate namespaces: `data Foo` and `interface Foo a` may
-- stand in one module, so an interface occurrence asks the scope at `NsIface`.  It
-- stands in one of four places, each with an origin of its own: a `Constraint` of a
-- `=>` predicate, at any depth of a type; a `Super` of an interface; a `Require` of
-- an impl; and the interface a `DImpl` implements, which is a use of the interface
-- and not a declaration of one.

-- Rewrites both identity layers of a declaration in one walk: [fTy] at each type
-- position, as `mapTyInDecl` takes it, and [fIface] at each interface occurrence,
-- given the field the occurrence is held in (`"constraintOrigin"`, `"superOrigin"`,
-- `"requireOrigin"` or `"implOrigin"`), its name and its origin.
--
-- It is one walk because `mapTyInDecl` rebuilds every type position of a declaration,
-- expression bodies included, so a second walk would allocate a second tree for each
-- declaration.  The stamp ignores the field name; `resolve_origins_test.mdk` reads it
-- to check each of the four places by name.
export
mapOriginsInDecl : (Ty -> (Ty, Bool)) ->
  (String -> String -> TyConOrigin -> TyConOrigin) ->
  Decl ->
  Decl
mapOriginsInDecl fTy fIface d =
  mapIfaceOccDeclLocal fIface (fst (mapTyInDecl (mapOriginsInTy fTy fIface) d))

-- `Constraint` is the ONE interface occurrence that lives inside a `Ty`, and
-- `TyConstrained` is itself a `Ty` node — so `mapTyInDecl`'s existing total
-- Ty-position walk already reaches every one of them, including the ones nested in
-- an interface method signature or an `EAnnot` inside a function body.  Rolling a
-- second `Ty` walk here would have to be kept in lockstep with `Ty`'s constructor
-- set AND with `mapTyInExpr`, which is exactly how the two drift.
--
-- The constraint rewrite runs BEFORE `fTy` sees the node, so a `fTy` that inspects
-- a `TyConstrained` observes the already-stamped constraints rather than a
-- half-rewritten node.  Nothing in the tree does that today; the order is fixed
-- here so it does not have to be rediscovered.
mapOriginsInTy : (Ty -> (Ty, Bool)) ->
  (String -> String -> TyConOrigin -> TyConOrigin) ->
  Ty ->
  (Ty, Bool)
mapOriginsInTy fTy fIface (TyConstrained cs t) =
  fTy (TyConstrained (map (mapConstraintOcc fIface) cs) t)
mapOriginsInTy fTy _ t = fTy t

-- Each function here updates the node it matched.  Building a new one from its fields
-- (`constraintUnresolved` and its peers) would reset an origin already stamped.
mapConstraintOcc : (String -> String -> TyConOrigin -> TyConOrigin) ->
  Constraint ->
  Constraint
mapConstraintOcc f (c@(Constraint { constraintHead = n, constraintOrigin = o })) =
  Constraint { c | constraintOrigin = f "constraintOrigin" n o }

mapSuperOcc : (String -> String -> TyConOrigin -> TyConOrigin) -> Super -> Super
mapSuperOcc f (s@(Super { superHead = n, superOrigin = o })) =
  Super { s | superOrigin = f "superOrigin" n o }

mapRequireOcc : (String -> String -> TyConOrigin -> TyConOrigin) ->
  Require ->
  Require
mapRequireOcc f (r@(Require { requireHead = n, requireOrigin = o })) =
  Require { r | requireOrigin = f "requireOrigin" n o }

-- The three occurrences held in a declaration's own fields, which no type callback
-- reaches: `DInterface.supers`, `DImpl.reqs` and `DImpl.iface`.  `DAttrib` wraps the
-- declaration an attribute annotates.
mapIfaceOccDeclLocal : (String -> String -> TyConOrigin -> TyConOrigin) ->
  Decl ->
  Decl
mapIfaceOccDeclLocal f (d@(DInterface { ifaceOrigin = _, supers })) =
  DInterface { d | supers = map (mapSuperOcc f) supers }
mapIfaceOccDeclLocal f (d@(DImpl { implOrigin = o, iface = n, reqs })) = DImpl { d |
  implOrigin = f "implOrigin" n o,
  reqs = map (mapRequireOcc f) reqs,
}
mapIfaceOccDeclLocal f (DAttrib attrs d) =
  DAttrib attrs (mapIfaceOccDeclLocal f d)
mapIfaceOccDeclLocal _ (d@(DTypeSig _ _ _ _ | DExtern _ | DFunDef _ _ _ _ _ _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DTypeAlias {} | DNewtype {} | DLetGroup _ _)) =
  d

-- The interface peer of `aliasStampHead`/`fillDeclOrigin`: fill in ONLY a
-- still-unresolved origin.  The carrier tag is IGNORED here on purpose — which
-- syntactic position spelled an interface name has no bearing on which module
-- declared it, and a stamper that behaved differently per position would be a bug.
-- Only the probe reads the tag.
--
-- An interface name in no scope keeps `OriginUnresolved`
-- — there is no module to attribute it to, and resolve's `checkConstraint` chain
-- has already reported it (`UnknownInterface`; errors accumulate, so the tree still
-- reaches typecheck).  The question is asked in the interface namespace, which
-- a type of the same spelling never answers.
fillIfaceOccOrigin : ScopeAnswer ->
  String ->
  String ->
  TyConOrigin ->
  TyConOrigin
fillIfaceOccOrigin answer _ n o = headOrigin (answer NsIface) n o

-- ── what a driver calls ───────────────────────────────────────────────────
-- The typecheck module drivers call the stamp in their preamble, as they call the
-- binder-id mint (`stampTopScope`).  `medaka build` enters typecheck in a separate
-- emitter process, through the same module drivers as `run`, so an identity handed
-- on from a `check` driver would never reach it.

-- Acquire identity for a whole module GRAPH: each module, core's text as the
-- prelude pass included, is stamped from what its own scope answers ([answer]),
-- so a test sibling reads its subject's private heads as resolve's scope does.
-- Returns the stamped prelude and the stamped modules.
export
stampGraphTyOrigins : (String -> ScopeAnswer) ->
  List Decl ->
  List (String, List Decl) ->
  (List Decl, List (String, List Decl))
stampGraphTyOrigins answer coreDecls modules =
  stageBump "typecheck.drive"
  let stamp mid prog = stampOneModule mid (answer mid) prog
  (stamp "core" coreDecls, map (m => (fst m, stamp (fst m) (snd m))) modules)

-- Both identity layers for ONE module, in one place so the prelude pass above and
-- the per-module walk below cannot drift apart — the `evalModulesWith`/`cevalModules`
-- lockstep hazard, in miniature.  Declarations first, then the occurrence heads
-- (type AND interface, one walk): the two are independent (the occurrence answers
-- read spellings, not origins), so the order is for readability only.
stampOneModule : String -> ScopeAnswer -> List Decl -> List Decl
stampOneModule mid answer prog =
  stampTyOriginsWith (answer NsCtor) answer (stampDeclOrigins mid prog)
# DESUGAR
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "NameRef" true) (mem "Ident" true) (mem "Ns" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "KindAnn" true) (mem "mapTyInDecl" false) (mem "Constraint" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UsePath" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "anyList" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "fillPatNode" false) (mem "fillRecordNode" false))))
(DUse false (UseGroup ("frontend" "resolve_imports") ((mem "usePathsOf" false))))
(DUse false (UseGroup ("frontend" "resolve_stamp") ((mem "headOrigin" false))))
(DTypeSig true "stampTyOrigins" (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "stampTyOrigins" () (EApp (EVar "stampTyOriginsWith") (ELam (PWild) (EVar "None"))))
(DTypeAlias false "ScopeAnswer" () (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DTypeSig false "stampTyOriginsWith" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "stampTyOriginsWith" ((PVar "reference") (PVar "answer") (PVar "decls")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "stampDeclTyOrigins") (EApp (EVar "moduleAliasNames") (EVar "decls"))) (EVar "answer")) (EVar "reference"))) (EVar "decls")))
(DTypeSig false "moduleAliasNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleAliasNames" ((PVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "aliasOfUsePath")) (EApp (EVar "usePathsOf") (EVar "decls"))))
(DTypeSig false "aliasOfUsePath" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "aliasOfUsePath" ((PCon "UseAlias" PWild (PVar "a"))) (EListLit (EVar "a")))
(DFunDef false "aliasOfUsePath" (PWild) (EListLit))
(DTypeSig true "aliasModuleOf" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "aliasModuleOf" ((PAs "path" (PCon "UseAlias" PWild (PVar "a")))) (EListLit (ETuple (EVar "a") (EApp (EVar "useModId") (EVar "path")))))
(DFunDef false "aliasModuleOf" (PWild) (EListLit))
(DTypeSig false "stampDeclTyOrigins" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "stampDeclTyOrigins" ((PVar "aliases") (PVar "answer") (PVar "reference") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "unqualAliasDecl") (EVar "aliases")) (EVar "answer")) (EVar "reference")) (EApp (EApp (EVar "stampDeclKinds") (EVar "answer")) (EApp (EApp (EApp (EVar "mapOriginsInDecl") (EApp (EApp (EVar "stampTyHead") (EVar "aliases")) (EVar "answer"))) (EApp (EVar "fillIfaceOccOrigin") (EVar "answer"))) (EVar "d")))))
(DTypeSig false "stampDeclKinds" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DData" ((rf "dataParamKinds" None) (rf "dataCtorBinders" None)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataParamKinds" (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "dataParamKinds"))) (fa "dataCtorBinders" (EApp (EApp (EVar "map") (EApp (EVar "stampBinders") (EVar "answer"))) (EVar "dataCtorBinders"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DNewtype" ((rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None)) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeParamKinds" (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "newtypeParamKinds"))) (fa "newtypeCtorBinders" (EApp (EApp (EVar "stampBinders") (EVar "answer")) (EVar "newtypeCtorBinders"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasParamKinds" None)) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasParamKinds" (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "tyAliasParamKinds"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DInterface" ((rf "typaramKinds" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "typaramKinds" (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "typaramKinds"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDeclKinds") (EVar "answer")) (EVar "inner"))))
(DFunDef false "stampDeclKinds" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DImpl" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "stampBinders" (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))
(DFunDef false "stampBinders" ((PVar "answer") (PVar "binders")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EApp (EVar "stampKind") (EVar "answer")) (EApp (EVar "snd") (EVar "b")))))) (EVar "binders")))
(DTypeSig false "stampKind" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "KindAnn") (TyCon "KindAnn"))))
(DFunDef false "stampKind" ((PVar "answer") (PCon "KindAuthority" (PVar "l") (PCon "OriginUnresolved") (PVar "pat") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "KindAuthority") (EVar "l")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsEffect"))) (EVar "l")) (EVar "OriginUnresolved"))) (EVar "pat")) (EVar "loc")))
(DFunDef false "stampKind" ((PVar "answer") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "KindArrow") (EApp (EApp (EVar "stampKind") (EVar "answer")) (EVar "a"))) (EApp (EApp (EVar "stampKind") (EVar "answer")) (EVar "b"))))
(DFunDef false "stampKind" (PWild (PVar "k")) (EVar "k"))
(DTypeSig false "stampTyHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "stampTyHead" ((PVar "aliases") (PVar "answer") (PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EVar "o") (arm (PCon "OriginUnresolved") () (EMatch (EApp (EApp (EApp (EVar "aliasStampHead") (EVar "aliases")) (EVar "n")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsType"))) (EVar "n")) (EVar "o"))) (arm (PCon "Some" (PTuple (PVar "name") (PVar "origin"))) () (ETuple (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConName" (EVar "name")) (fa "tyConOrigin" (EVar "origin")))) (EVar "True"))) (arm (PCon "None") () (ETuple (EVar "t") (EVar "False"))))) (arm (PCon "OriginBuiltin") () (ETuple (EVar "t") (EVar "False"))) (arm (PCon "OriginModule" PWild) () (ETuple (EVar "t") (EVar "False")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyEffect" (PVar "atoms") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "atoms2") (PVar "changed")) (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EVar "atoms"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "atoms2")) (EVar "tail")) (EVar "t")) (EVar "changed")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyRow" (PVar "atoms") (PVar "tail") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "atoms2") (PVar "changed")) (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EVar "atoms"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EVar "atoms2")) (EVar "tail")) (EVar "l")) (EVar "changed")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyNamed" (PVar "n") (PVar "t") (PCon "Some" (PVar "a")))) (EMatch (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EListLit (EVar "a"))) (arm (PTuple (PList (PVar "a2")) (PVar "changed")) () (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EApp (EVar "Some") (EVar "a2"))) (EVar "changed"))) (arm PWild () (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EApp (EVar "Some") (EVar "a"))) (EVar "False")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBlock (DoLet false false (PVar "ps2") (EApp (EApp (EVar "map") (EApp (EVar "stampQualTerm") (EVar "answer"))) (EVar "ps"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "ps2")) (EVar "l")) (EApp (EApp (EVar "anyList") (EVar "isLabelledTerm")) (EVar "ps"))))))
(DFunDef false "stampTyHead" ((PList) PWild (PAs "t" (PCon "TyConstrained" PWild PWild))) (ETuple (EVar "t") (EVar "False")))
(DFunDef false "stampTyHead" ((PVar "aliases") (PVar "answer") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (ETuple (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EVar "map") (EApp (EVar "unqualConstraint") (EApp (EApp (EVar "aliasCtx") (EVar "aliases")) (EVar "answer")))) (EVar "cs"))) (EVar "t")) (EVar "True")))
(DFunDef false "stampTyHead" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig false "stampQualTerm" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy"))))
(DFunDef false "stampQualTerm" ((PVar "answer") (PCon "EPIn" (PVar "l") (PCon "OriginUnresolved") (PVar "s"))) (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsEffect"))) (EVar "l")) (EVar "OriginUnresolved"))) (EVar "s")))
(DFunDef false "stampQualTerm" (PWild (PVar "p")) (EVar "p"))
(DTypeSig false "isLabelledTerm" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isLabelledTerm" ((PCon "EPIn" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isLabelledTerm" (PWild) (EVar "False"))
(DTypeSig false "stampEffAtoms" (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Bool")))))
(DFunDef false "stampEffAtoms" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "stampEffAtoms" ((PVar "answer") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "c")) (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EVar "rest"))) (DoExpr (EMatch (EFieldAccess (EVar "a") "eatOrigin") (arm (PCon "OriginUnresolved") () (EMatch (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsEffect"))) (EFieldAccess (EVar "a") "eatLabel")) (EVar "OriginUnresolved")) (arm (PCon "OriginUnresolved") () (ETuple (EBinOp "::" (EVar "a") (EVar "rest2")) (EVar "c"))) (arm (PVar "o") () (ETuple (EBinOp "::" (EVariantUpdate "EffAtomTy" (EVar "a") ((fa "eatOrigin" (EVar "o")))) (EVar "rest2")) (EVar "True"))))) (arm PWild () (ETuple (EBinOp "::" (EVar "a") (EVar "rest2")) (EVar "c")))))))
(DTypeSig false "aliasStampHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TyConOrigin")))))))
(DFunDef false "aliasStampHead" (PWild PWild (PCon "OriginUnresolved")) (EVar "None"))
(DFunDef false "aliasStampHead" ((PVar "aliases") (PVar "n") (PVar "o")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "unqualAliasTyName") (EVar "aliases")) (EVar "n")) (EVar "o"))))
(DTypeSig false "unqualAliasTyName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualAliasTyName" ((PVar "aliases") (PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "a") (PVar "base")) ((GBool (EApp (EApp (EVar "contains") (EVar "a")) (EVar "aliases")))) (EVar "base")) (arm PWild () (EVar "n"))))
(DTypeSig false "unqualAliasDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "unqualAliasDecl" ((PList) PWild PWild (PVar "d")) (EVar "d"))
(DFunDef false "unqualAliasDecl" ((PVar "aliases") (PVar "answer") (PVar "reference") (PVar "d")) (EApp (EApp (EVar "unqualDecl") (ERecordUpdate (EApp (EApp (EVar "aliasCtx") (EVar "aliases")) (EVar "answer")) ((fa "acReference" (EVar "reference"))))) (EVar "d")))
(DData Private "AliasCtx" () ((variant "AliasCtx" (ConNamed (field "acAliases" (TyApp (TyCon "List") (TyCon "String"))) (field "acAnswer" (TyCon "ScopeAnswer")) (field "acReference" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))))) ())
(DTypeSig false "aliasCtx" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyCon "AliasCtx"))))
(DFunDef false "aliasCtx" ((PVar "aliases") (PVar "answer")) (ERecordCreate "AliasCtx" ((fa "acAliases" (EVar "aliases")) (fa "acAnswer" (EVar "answer")) (fa "acReference" (ELam (PWild) (EVar "None"))))))
(DTypeSig false "unqualCtor" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualCtor" () (EApp (EVar "unqualIfExported") (ELam ((PVar "n") (PVar "answer")) (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsCtor")) (EVar "answer")) (EVar "n")))))
(DTypeSig false "unqualCtorOcc" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "Expr"))))
(DFunDef false "unqualCtorOcc" ((PVar "ctx") (PVar "n")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "n"))) (DoExpr (EIf (EBinOp "==" (EVar "base") (EVar "n")) (EApp (EVar "EVar") (EVar "n")) (EMatch (EApp (EFieldAccess (EVar "ctx") "acReference") (EVar "n")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "ERef") (EVar "base")) (EVar "r"))) (arm (PCon "None") () (EApp (EVar "EVar") (EVar "base"))))))))
(DTypeSig false "unqualHead" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualHead" () (EApp (EVar "unqualIfExported") (ELam ((PVar "n") (PVar "answer")) (EBinOp "||" (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsCtor")) (EVar "answer")) (EVar "n")) (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsType")) (EVar "answer")) (EVar "n"))))))
(DTypeSig false "unqualIfaceName" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualIfaceName" () (EApp (EVar "unqualIfExported") (ELam ((PVar "n") (PVar "answer")) (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsIface")) (EVar "answer")) (EVar "n")))))
(DTypeSig false "bindsIn" (TyFun (TyCon "Ns") (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "bindsIn" ((PVar "ns") (PVar "answer") (PVar "n")) (EMatch (EApp (EApp (EVar "answer") (EVar "ns")) (EVar "n")) (arm (PCon "Some" (PCon "Global" (PCon "Ident" (PVar "found") PWild PWild))) () (EBinOp "==" (EVar "found") (EVar "ns"))) (arm PWild () (EVar "False"))))
(DTypeSig false "unqualIfExported" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "ScopeAnswer") (TyCon "Bool"))) (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "unqualIfExported" ((PVar "exported") (PVar "ctx") (PVar "n")) (EMatch (EApp (EApp (EVar "S.indexOf") (ELit (LString "."))) (EVar "n")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "contains") (EApp (EApp (EVar "S.take") (EVar "at")) (EVar "n"))) (EFieldAccess (EVar "ctx") "acAliases")) (EApp (EApp (EVar "exported") (EVar "n")) (EFieldAccess (EVar "ctx") "acAnswer"))))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "S.drop") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (ELit (LString "."))) (EVar "base")) (EVar "n") (EVar "base"))))) (arm PWild () (EVar "n"))))
(DTypeSig false "unqualSuper" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Super") (TyCon "Super"))))
(DFunDef false "unqualSuper" ((PVar "ctx") (PAs "s" (PRec "Super" ((rf "superHead" (PVar "n"))) false))) (EVariantUpdate "Super" (EVar "s") ((fa "superHead" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))))))
(DTypeSig false "unqualRequire" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Require") (TyCon "Require"))))
(DFunDef false "unqualRequire" ((PVar "ctx") (PAs "r" (PRec "Require" ((rf "requireHead" (PVar "n"))) false))) (EVariantUpdate "Require" (EVar "r") ((fa "requireHead" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))))))
(DTypeSig false "unqualConstraint" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Constraint") (TyCon "Constraint"))))
(DFunDef false "unqualConstraint" ((PVar "ctx") (PAs "c" (PRec "Constraint" ((rf "constraintHead" (PVar "n"))) false))) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintHead" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))))))
(DTypeSig false "unqualDecl" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DFunDef" (PVar "p") (PVar "n") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "p")) (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))) (EVar "site")) (EVar "bid")))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DProp" (PVar "p") (PVar "n") (PVar "params") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "p")) (EVar "n")) (EVar "params")) (EVar "loc")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DTest" (PVar "p") (PVar "n") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "p")) (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DLetGroup" (PVar "p") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "p")) (EApp (EApp (EVar "map") (EApp (EVar "unqualLetBind") (EVar "ctx"))) (EVar "binds"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PAs "d" (PRec "DInterface" ((rf "supers" None) (rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "supers" (EApp (EApp (EVar "map") (EApp (EVar "unqualSuper") (EVar "ctx"))) (EVar "supers"))) (fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "unqualIfaceMethod") (EVar "ctx"))) (EVar "methods"))))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PAs "d" (PRec "DImpl" ((rf "iface" (PVar "n")) (rf "reqs" None) (rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "iface" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))) (fa "reqs" (EApp (EApp (EVar "map") (EApp (EVar "unqualRequire") (EVar "ctx"))) (EVar "reqs"))) (fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "unqualImplMethod") (EVar "ctx"))) (EVar "methods"))))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "unqualDecl") (EVar "ctx")) (EVar "inner"))))
(DFunDef false "unqualDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "unqualIfaceMethod" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "unqualIfaceMethod" (PWild (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "unqualIfaceMethod" ((PVar "ctx") (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EVar "map") (EApp (EVar "unqualClause") (EVar "ctx"))) (EVar "clauses"))))) (EVar "mloc")))
(DTypeSig false "unqualImplMethod" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod"))))
(DFunDef false "unqualImplMethod" ((PVar "ctx") (PCon "ImplMethod" (PVar "nm") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EApp (EApp (EVar "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualPat" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "unqualPat" ((PVar "ctx") (PVar "p")) (EApp (EApp (EVar "unqualPatHead") (EVar "ctx")) (EApp (EApp (EApp (EVar "fillPatNode") (EApp (EVar "headOrigin") (EFieldAccess (EVar "ctx") "acReference"))) (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "p"))))
(DTypeSig false "unqualPatHead" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "unqualPatHead" ((PVar "ctx") (PCon "PCon" (PVar "c") (PVar "o") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "c"))) (EVar "o")) (EVar "ps")))
(DFunDef false "unqualPatHead" ((PVar "ctx") (PCon "PRec" (PVar "c") (PVar "o") (PVar "fs") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "c"))) (EVar "o")) (EVar "fs")) (EVar "rest")))
(DFunDef false "unqualPatHead" (PWild (PVar "p")) (EVar "p"))
(DTypeSig false "unqualExpr" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "unqualExpr" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "ELit") (EVar "l")))
(DFunDef false "unqualExpr" (PWild (PCon "ENumLit" (PVar "n") (PVar "d") (PVar "lx"))) (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "d")) (EVar "lx")))
(DFunDef false "unqualExpr" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "d") (PVar "lx"))) (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "d")) (EVar "lx")))
(DFunDef false "unqualExpr" (PWild (PCon "EMethodRef" (PVar "m"))) (EApp (EVar "EMethodRef") (EVar "m")))
(DFunDef false "unqualExpr" (PWild (PCon "EDictApp" (PVar "d"))) (EApp (EVar "EDictApp") (EVar "d")))
(DFunDef false "unqualExpr" (PWild (PCon "EMethodAt" (PVar "name") (PVar "r") (PVar "ev"))) (EApp (EApp (EApp (EVar "EMethodAt") (EVar "name")) (EVar "r")) (EVar "ev")))
(DFunDef false "unqualExpr" (PWild (PCon "EDictAt" (PVar "name") (PVar "r") (PVar "ev"))) (EApp (EApp (EApp (EVar "EDictAt") (EVar "name")) (EVar "r")) (EVar "ev")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EVarAt" (PVar "n") (PVar "a"))) (EApp (EApp (EVar "EVarAt") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "n"))) (EVar "a")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ERef" (PVar "n") (PVar "r"))) (EApp (EApp (EVar "ERef") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "n"))) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EVar" (PVar "n"))) (EApp (EApp (EVar "unqualCtorOcc") (EVar "ctx")) (EVar "n")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "f"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "x"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "ELam") (EApp (EApp (EVar "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e1"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e2"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EVar "map") (EApp (EVar "unqualLetBind") (EVar "ctx"))) (EVar "binds"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EApp (EApp (EVar "map") (EApp (EVar "unqualArm") (EVar "ctx"))) (EVar "arms"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EApp (EVar "EIf") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "c"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "t"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "el"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "a"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "b"))) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EUnOp" (PVar "op") (PVar "a") (PVar "r"))) (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "a"))) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "a"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "b"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EFieldAccess" (PVar "e0") (PVar "f") (PVar "r"))) (EApp (EApp (EApp (EVar "EFieldAccess") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EVar "f")) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ETuple" (PVar "es"))) (EApp (EVar "ETuple") (EApp (EApp (EVar "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EListLit" (PVar "es"))) (EApp (EVar "EListLit") (EApp (EApp (EVar "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "EArrayLit") (EApp (EApp (EVar "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeList") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "lo"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeArray") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "lo"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "ESlice") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "lo"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EApp (EApp (EVar "EIndex") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "i"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EVar "t")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EVar "t")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EVar "unqualStmts") (EVar "ctx")) (EVar "stmts"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EVar "unqualStmts") (EVar "ctx")) (EVar "stmts"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EVar "map") (EApp (EVar "unqualInterp") (EVar "ctx"))) (EVar "parts"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EVar "map") (EApp (EVar "unqualGuardArm") (EVar "ctx"))) (EVar "arms"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PAs "e" (POr (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild)))) (EApp (EApp (EVar "unqualRecordHead") (EVar "ctx")) (EApp (EApp (EApp (EVar "fillRecordNode") (EApp (EVar "headOrigin") (EFieldAccess (EVar "ctx") "acReference"))) (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "e"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "EMapLit") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EApp (EApp (EVar "map") (EApp (EVar "unqualKv") (EVar "ctx"))) (EVar "kvs"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "ESetLit") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EApp (EApp (EVar "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EApp (EApp (EVar "EAsPat") (EVar "x")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EOrPat" (PVar "es"))) (EApp (EVar "EOrPat") (EApp (EApp (EVar "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ESection" (PVar "s"))) (EApp (EVar "ESection") (EApp (EApp (EVar "unqualSection") (EVar "ctx")) (EVar "s"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualLetBind" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "unqualLetBind" ((PVar "ctx") (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "unqualClause") (EVar "ctx"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "unqualClause" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "unqualClause" ((PVar "ctx") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "FunClause") (EApp (EApp (EVar "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualArm" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Arm") (TyCon "Arm"))))
(DFunDef false "unqualArm" ((PVar "ctx") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "unqualGuard") (EVar "ctx"))) (EVar "gs"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualGuard" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Guard") (TyCon "Guard"))))
(DFunDef false "unqualGuard" ((PVar "ctx") (PCon "GBool" (PVar "e"))) (EApp (EVar "GBool") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualGuard" ((PVar "ctx") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualGuardArm" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))
(DFunDef false "unqualGuardArm" ((PVar "ctx") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "GuardArm") (EApp (EApp (EVar "map") (EApp (EVar "unqualGuard") (EVar "ctx"))) (EVar "gs"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualStmts" (TyFun (TyCon "AliasCtx") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "unqualStmts" ((PVar "ctx") (PVar "stmts")) (EApp (EApp (EVar "map") (EApp (EVar "unqualStmt") (EVar "ctx"))) (EVar "stmts")))
(DTypeSig false "unqualStmt" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoExpr" (PVar "e"))) (EApp (EVar "DoExpr") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "DoBind") (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))) (EVar "site")))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "DoAssign") (EVar "x")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualInterp" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "InterpPart") (TyCon "InterpPart"))))
(DFunDef false "unqualInterp" (PWild (PCon "InterpStr" (PVar "s"))) (EApp (EVar "InterpStr") (EVar "s")))
(DFunDef false "unqualInterp" ((PVar "ctx") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualRecordHead" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "unqualRecordHead" ((PVar "ctx") (PCon "ERecordCreate" (PVar "n") (PVar "o") (PVar "fs"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EVar "o")) (EVar "fs")))
(DFunDef false "unqualRecordHead" ((PVar "ctx") (PCon "EVariantUpdate" (PVar "n") (PVar "o") (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EVar "o")) (EVar "e")) (EVar "fs")))
(DFunDef false "unqualRecordHead" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "unqualKv" (TyFun (TyCon "AliasCtx") (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "unqualKv" ((PVar "ctx") (PTuple (PVar "k") (PVar "v"))) (ETuple (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "k")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "v"))))
(DTypeSig false "unqualSection" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Section") (TyCon "Section"))))
(DFunDef false "unqualSection" (PWild (PCon "SecBare" (PVar "op") (PVar "at"))) (EApp (EApp (EVar "SecBare") (EVar "op")) (EVar "at")))
(DFunDef false "unqualSection" ((PVar "ctx") (PCon "SecRight" (PVar "op") (PVar "e") (PVar "at"))) (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))) (EVar "at")))
(DFunDef false "unqualSection" ((PVar "ctx") (PCon "SecLeft" (PVar "e") (PVar "op") (PVar "at"))) (EApp (EApp (EApp (EVar "SecLeft") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))) (EVar "op")) (EVar "at")))
(DTypeSig true "stampDeclOrigins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "stampDeclOrigins" ((PVar "mid") (PVar "decls")) (EApp (EApp (EVar "map") (EApp (EVar "stampDeclOrigin") (EVar "mid"))) (EVar "decls")))
(DTypeSig false "stampDeclOrigin" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DData" ((rf "dataOrigin" (PVar "o"))) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DNewtype" ((rf "newtypeOrigin" (PVar "o"))) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasOrigin" (PVar "o"))) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" (PVar "o"))) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "ifaceOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PCon "DEffect" (PVar "pub") (PVar "n") (PVar "dom") (PVar "axes") (PVar "o") (PVar "l"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "pub")) (EVar "n")) (EVar "dom")) (EVar "axes")) (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))) (EVar "l")))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDeclOrigin") (EVar "mid")) (EVar "d"))))
(DFunDef false "stampDeclOrigin" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DUse" PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DImpl" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "fillDeclOrigin" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))
(DFunDef false "fillDeclOrigin" ((PVar "mid") (PCon "OriginUnresolved")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EVar "OriginUnresolved") (EApp (EVar "OriginModule") (EVar "mid"))))
(DFunDef false "fillDeclOrigin" (PWild (PCon "OriginBuiltin")) (EVar "OriginBuiltin"))
(DFunDef false "fillDeclOrigin" (PWild (PAs "o" (PCon "OriginModule" PWild))) (EVar "o"))
(DTypeSig true "mapOriginsInDecl" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "mapOriginsInDecl" ((PVar "fTy") (PVar "fIface") (PVar "d")) (EApp (EApp (EVar "mapIfaceOccDeclLocal") (EVar "fIface")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyInDecl") (EApp (EApp (EVar "mapOriginsInTy") (EVar "fTy")) (EVar "fIface"))) (EVar "d")))))
(DTypeSig false "mapOriginsInTy" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "mapOriginsInTy" ((PVar "fTy") (PVar "fIface") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EVar "fTy") (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EVar "map") (EApp (EVar "mapConstraintOcc") (EVar "fIface"))) (EVar "cs"))) (EVar "t"))))
(DFunDef false "mapOriginsInTy" ((PVar "fTy") PWild (PVar "t")) (EApp (EVar "fTy") (EVar "t")))
(DTypeSig false "mapConstraintOcc" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Constraint") (TyCon "Constraint"))))
(DFunDef false "mapConstraintOcc" ((PVar "f") (PAs "c" (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o"))) false))) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "constraintOrigin"))) (EVar "n")) (EVar "o"))))))
(DTypeSig false "mapSuperOcc" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Super") (TyCon "Super"))))
(DFunDef false "mapSuperOcc" ((PVar "f") (PAs "s" (PRec "Super" ((rf "superHead" (PVar "n")) (rf "superOrigin" (PVar "o"))) false))) (EVariantUpdate "Super" (EVar "s") ((fa "superOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "superOrigin"))) (EVar "n")) (EVar "o"))))))
(DTypeSig false "mapRequireOcc" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Require") (TyCon "Require"))))
(DFunDef false "mapRequireOcc" ((PVar "f") (PAs "r" (PRec "Require" ((rf "requireHead" (PVar "n")) (rf "requireOrigin" (PVar "o"))) false))) (EVariantUpdate "Require" (EVar "r") ((fa "requireOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "requireOrigin"))) (EVar "n")) (EVar "o"))))))
(DTypeSig false "mapIfaceOccDeclLocal" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "mapIfaceOccDeclLocal" ((PVar "f") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild) (rf "supers" None)) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "supers" (EApp (EApp (EVar "map") (EApp (EVar "mapSuperOcc") (EVar "f"))) (EVar "supers"))))))
(DFunDef false "mapIfaceOccDeclLocal" ((PVar "f") (PAs "d" (PRec "DImpl" ((rf "implOrigin" (PVar "o")) (rf "iface" (PVar "n")) (rf "reqs" None)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "implOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "implOrigin"))) (EVar "n")) (EVar "o"))) (fa "reqs" (EApp (EApp (EVar "map") (EApp (EVar "mapRequireOcc") (EVar "f"))) (EVar "reqs"))))))
(DFunDef false "mapIfaceOccDeclLocal" ((PVar "f") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "mapIfaceOccDeclLocal") (EVar "f")) (EVar "d"))))
(DFunDef false "mapIfaceOccDeclLocal" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "fillIfaceOccOrigin" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))))
(DFunDef false "fillIfaceOccOrigin" ((PVar "answer") PWild (PVar "n") (PVar "o")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsIface"))) (EVar "n")) (EVar "o")))
(DTypeSig true "stampGraphTyOrigins" (TyFun (TyFun (TyCon "String") (TyCon "ScopeAnswer")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "stampGraphTyOrigins" ((PVar "answer") (PVar "coreDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "typecheck.drive")))) (DoLet false true (PVar "stamp") (ELam ((PVar "mid")) (ELam ((PVar "prog")) (EApp (EApp (EApp (EVar "stampOneModule") (EVar "mid")) (EApp (EVar "answer") (EVar "mid"))) (EVar "prog"))))) (DoExpr (ETuple (EApp (EApp (EVar "stamp") (ELit (LString "core"))) (EVar "coreDecls")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "fst") (EVar "m")) (EApp (EApp (EVar "stamp") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "snd") (EVar "m")))))) (EVar "modules"))))))
(DTypeSig false "stampOneModule" (TyFun (TyCon "String") (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "stampOneModule" ((PVar "mid") (PVar "answer") (PVar "prog")) (EApp (EApp (EApp (EVar "stampTyOriginsWith") (EApp (EVar "answer") (EVar "NsCtor"))) (EVar "answer")) (EApp (EApp (EVar "stampDeclOrigins") (EVar "mid")) (EVar "prog"))))
# MARK
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "NameRef" true) (mem "Ident" true) (mem "Ns" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "KindAnn" true) (mem "mapTyInDecl" false) (mem "Constraint" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UsePath" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "anyList" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "fillPatNode" false) (mem "fillRecordNode" false))))
(DUse false (UseGroup ("frontend" "resolve_imports") ((mem "usePathsOf" false))))
(DUse false (UseGroup ("frontend" "resolve_stamp") ((mem "headOrigin" false))))
(DTypeSig true "stampTyOrigins" (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "stampTyOrigins" () (EApp (EVar "stampTyOriginsWith") (ELam (PWild) (EVar "None"))))
(DTypeAlias false "ScopeAnswer" () (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DTypeSig false "stampTyOriginsWith" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "stampTyOriginsWith" ((PVar "reference") (PVar "answer") (PVar "decls")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "stampDeclTyOrigins") (EApp (EVar "moduleAliasNames") (EVar "decls"))) (EVar "answer")) (EVar "reference"))) (EVar "decls")))
(DTypeSig false "moduleAliasNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleAliasNames" ((PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "aliasOfUsePath")) (EApp (EVar "usePathsOf") (EVar "decls"))))
(DTypeSig false "aliasOfUsePath" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "aliasOfUsePath" ((PCon "UseAlias" PWild (PVar "a"))) (EListLit (EVar "a")))
(DFunDef false "aliasOfUsePath" (PWild) (EListLit))
(DTypeSig true "aliasModuleOf" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "aliasModuleOf" ((PAs "path" (PCon "UseAlias" PWild (PVar "a")))) (EListLit (ETuple (EVar "a") (EApp (EVar "useModId") (EVar "path")))))
(DFunDef false "aliasModuleOf" (PWild) (EListLit))
(DTypeSig false "stampDeclTyOrigins" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "stampDeclTyOrigins" ((PVar "aliases") (PVar "answer") (PVar "reference") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "unqualAliasDecl") (EVar "aliases")) (EVar "answer")) (EVar "reference")) (EApp (EApp (EVar "stampDeclKinds") (EVar "answer")) (EApp (EApp (EApp (EVar "mapOriginsInDecl") (EApp (EApp (EVar "stampTyHead") (EVar "aliases")) (EVar "answer"))) (EApp (EVar "fillIfaceOccOrigin") (EVar "answer"))) (EVar "d")))))
(DTypeSig false "stampDeclKinds" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DData" ((rf "dataParamKinds" None) (rf "dataCtorBinders" None)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataParamKinds" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "dataParamKinds"))) (fa "dataCtorBinders" (EApp (EApp (EMethodRef "map") (EApp (EVar "stampBinders") (EVar "answer"))) (EVar "dataCtorBinders"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DNewtype" ((rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None)) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeParamKinds" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "newtypeParamKinds"))) (fa "newtypeCtorBinders" (EApp (EApp (EVar "stampBinders") (EVar "answer")) (EVar "newtypeCtorBinders"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasParamKinds" None)) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasParamKinds" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "tyAliasParamKinds"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PAs "d" (PRec "DInterface" ((rf "typaramKinds" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "typaramKinds" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "stampKind") (EVar "answer")))) (EVar "typaramKinds"))))))
(DFunDef false "stampDeclKinds" ((PVar "answer") (PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDeclKinds") (EVar "answer")) (EVar "inner"))))
(DFunDef false "stampDeclKinds" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DImpl" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "stampBinders" (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))
(DFunDef false "stampBinders" ((PVar "answer") (PVar "binders")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EApp (EVar "stampKind") (EVar "answer")) (EApp (EVar "snd") (EVar "b")))))) (EVar "binders")))
(DTypeSig false "stampKind" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "KindAnn") (TyCon "KindAnn"))))
(DFunDef false "stampKind" ((PVar "answer") (PCon "KindAuthority" (PVar "l") (PCon "OriginUnresolved") (PVar "pat") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "KindAuthority") (EVar "l")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsEffect"))) (EVar "l")) (EVar "OriginUnresolved"))) (EVar "pat")) (EVar "loc")))
(DFunDef false "stampKind" ((PVar "answer") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "KindArrow") (EApp (EApp (EVar "stampKind") (EVar "answer")) (EVar "a"))) (EApp (EApp (EVar "stampKind") (EVar "answer")) (EVar "b"))))
(DFunDef false "stampKind" (PWild (PVar "k")) (EVar "k"))
(DTypeSig false "stampTyHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "stampTyHead" ((PVar "aliases") (PVar "answer") (PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EVar "o") (arm (PCon "OriginUnresolved") () (EMatch (EApp (EApp (EApp (EVar "aliasStampHead") (EVar "aliases")) (EVar "n")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsType"))) (EVar "n")) (EVar "o"))) (arm (PCon "Some" (PTuple (PVar "name") (PVar "origin"))) () (ETuple (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConName" (EVar "name")) (fa "tyConOrigin" (EVar "origin")))) (EVar "True"))) (arm (PCon "None") () (ETuple (EVar "t") (EVar "False"))))) (arm (PCon "OriginBuiltin") () (ETuple (EVar "t") (EVar "False"))) (arm (PCon "OriginModule" PWild) () (ETuple (EVar "t") (EVar "False")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyEffect" (PVar "atoms") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "atoms2") (PVar "changed")) (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EVar "atoms"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "atoms2")) (EVar "tail")) (EVar "t")) (EVar "changed")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyRow" (PVar "atoms") (PVar "tail") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "atoms2") (PVar "changed")) (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EVar "atoms"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EVar "atoms2")) (EVar "tail")) (EVar "l")) (EVar "changed")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyNamed" (PVar "n") (PVar "t") (PCon "Some" (PVar "a")))) (EMatch (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EListLit (EVar "a"))) (arm (PTuple (PList (PVar "a2")) (PVar "changed")) () (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EApp (EVar "Some") (EVar "a2"))) (EVar "changed"))) (arm PWild () (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EApp (EVar "Some") (EVar "a"))) (EVar "False")))))
(DFunDef false "stampTyHead" (PWild (PVar "answer") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBlock (DoLet false false (PVar "ps2") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampQualTerm") (EVar "answer"))) (EVar "ps"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "ps2")) (EVar "l")) (EApp (EApp (EVar "anyList") (EVar "isLabelledTerm")) (EVar "ps"))))))
(DFunDef false "stampTyHead" ((PList) PWild (PAs "t" (PCon "TyConstrained" PWild PWild))) (ETuple (EVar "t") (EVar "False")))
(DFunDef false "stampTyHead" ((PVar "aliases") (PVar "answer") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (ETuple (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualConstraint") (EApp (EApp (EVar "aliasCtx") (EVar "aliases")) (EVar "answer")))) (EVar "cs"))) (EVar "t")) (EVar "True")))
(DFunDef false "stampTyHead" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig false "stampQualTerm" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy"))))
(DFunDef false "stampQualTerm" ((PVar "answer") (PCon "EPIn" (PVar "l") (PCon "OriginUnresolved") (PVar "s"))) (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsEffect"))) (EVar "l")) (EVar "OriginUnresolved"))) (EVar "s")))
(DFunDef false "stampQualTerm" (PWild (PVar "p")) (EVar "p"))
(DTypeSig false "isLabelledTerm" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isLabelledTerm" ((PCon "EPIn" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isLabelledTerm" (PWild) (EVar "False"))
(DTypeSig false "stampEffAtoms" (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Bool")))))
(DFunDef false "stampEffAtoms" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "stampEffAtoms" ((PVar "answer") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "c")) (EApp (EApp (EVar "stampEffAtoms") (EVar "answer")) (EVar "rest"))) (DoExpr (EMatch (EFieldAccess (EVar "a") "eatOrigin") (arm (PCon "OriginUnresolved") () (EMatch (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsEffect"))) (EFieldAccess (EVar "a") "eatLabel")) (EVar "OriginUnresolved")) (arm (PCon "OriginUnresolved") () (ETuple (EBinOp "::" (EVar "a") (EVar "rest2")) (EVar "c"))) (arm (PVar "o") () (ETuple (EBinOp "::" (EVariantUpdate "EffAtomTy" (EVar "a") ((fa "eatOrigin" (EVar "o")))) (EVar "rest2")) (EVar "True"))))) (arm PWild () (ETuple (EBinOp "::" (EVar "a") (EVar "rest2")) (EVar "c")))))))
(DTypeSig false "aliasStampHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TyConOrigin")))))))
(DFunDef false "aliasStampHead" (PWild PWild (PCon "OriginUnresolved")) (EVar "None"))
(DFunDef false "aliasStampHead" ((PVar "aliases") (PVar "n") (PVar "o")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "unqualAliasTyName") (EVar "aliases")) (EVar "n")) (EVar "o"))))
(DTypeSig false "unqualAliasTyName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualAliasTyName" ((PVar "aliases") (PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "a") (PVar "base")) ((GBool (EApp (EApp (EVar "contains") (EVar "a")) (EVar "aliases")))) (EVar "base")) (arm PWild () (EVar "n"))))
(DTypeSig false "unqualAliasDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "unqualAliasDecl" ((PList) PWild PWild (PVar "d")) (EVar "d"))
(DFunDef false "unqualAliasDecl" ((PVar "aliases") (PVar "answer") (PVar "reference") (PVar "d")) (EApp (EApp (EVar "unqualDecl") (ERecordUpdate (EApp (EApp (EVar "aliasCtx") (EVar "aliases")) (EVar "answer")) ((fa "acReference" (EVar "reference"))))) (EVar "d")))
(DData Private "AliasCtx" () ((variant "AliasCtx" (ConNamed (field "acAliases" (TyApp (TyCon "List") (TyCon "String"))) (field "acAnswer" (TyCon "ScopeAnswer")) (field "acReference" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))))) ())
(DTypeSig false "aliasCtx" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopeAnswer") (TyCon "AliasCtx"))))
(DFunDef false "aliasCtx" ((PVar "aliases") (PVar "answer")) (ERecordCreate "AliasCtx" ((fa "acAliases" (EVar "aliases")) (fa "acAnswer" (EVar "answer")) (fa "acReference" (ELam (PWild) (EVar "None"))))))
(DTypeSig false "unqualCtor" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualCtor" () (EApp (EVar "unqualIfExported") (ELam ((PVar "n") (PVar "answer")) (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsCtor")) (EVar "answer")) (EVar "n")))))
(DTypeSig false "unqualCtorOcc" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "Expr"))))
(DFunDef false "unqualCtorOcc" ((PVar "ctx") (PVar "n")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "n"))) (DoExpr (EIf (EBinOp "==" (EVar "base") (EVar "n")) (EApp (EVar "EVar") (EVar "n")) (EMatch (EApp (EFieldAccess (EVar "ctx") "acReference") (EVar "n")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "ERef") (EVar "base")) (EVar "r"))) (arm (PCon "None") () (EApp (EVar "EVar") (EVar "base"))))))))
(DTypeSig false "unqualHead" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualHead" () (EApp (EVar "unqualIfExported") (ELam ((PVar "n") (PVar "answer")) (EBinOp "||" (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsCtor")) (EVar "answer")) (EVar "n")) (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsType")) (EVar "answer")) (EVar "n"))))))
(DTypeSig false "unqualIfaceName" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unqualIfaceName" () (EApp (EVar "unqualIfExported") (ELam ((PVar "n") (PVar "answer")) (EApp (EApp (EApp (EVar "bindsIn") (EVar "NsIface")) (EVar "answer")) (EVar "n")))))
(DTypeSig false "bindsIn" (TyFun (TyCon "Ns") (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "bindsIn" ((PVar "ns") (PVar "answer") (PVar "n")) (EMatch (EApp (EApp (EVar "answer") (EVar "ns")) (EVar "n")) (arm (PCon "Some" (PCon "Global" (PCon "Ident" (PVar "found") PWild PWild))) () (EBinOp "==" (EVar "found") (EVar "ns"))) (arm PWild () (EVar "False"))))
(DTypeSig false "unqualIfExported" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "ScopeAnswer") (TyCon "Bool"))) (TyFun (TyCon "AliasCtx") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "unqualIfExported" ((PVar "exported") (PVar "ctx") (PVar "n")) (EMatch (EApp (EApp (EVar "S.indexOf") (ELit (LString "."))) (EVar "n")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "contains") (EApp (EApp (EVar "S.take") (EVar "at")) (EVar "n"))) (EFieldAccess (EVar "ctx") "acAliases")) (EApp (EApp (EVar "exported") (EVar "n")) (EFieldAccess (EVar "ctx") "acAnswer"))))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "S.drop") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (ELit (LString "."))) (EVar "base")) (EVar "n") (EVar "base"))))) (arm PWild () (EVar "n"))))
(DTypeSig false "unqualSuper" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Super") (TyCon "Super"))))
(DFunDef false "unqualSuper" ((PVar "ctx") (PAs "s" (PRec "Super" ((rf "superHead" (PVar "n"))) false))) (EVariantUpdate "Super" (EVar "s") ((fa "superHead" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))))))
(DTypeSig false "unqualRequire" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Require") (TyCon "Require"))))
(DFunDef false "unqualRequire" ((PVar "ctx") (PAs "r" (PRec "Require" ((rf "requireHead" (PVar "n"))) false))) (EVariantUpdate "Require" (EVar "r") ((fa "requireHead" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))))))
(DTypeSig false "unqualConstraint" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Constraint") (TyCon "Constraint"))))
(DFunDef false "unqualConstraint" ((PVar "ctx") (PAs "c" (PRec "Constraint" ((rf "constraintHead" (PVar "n"))) false))) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintHead" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))))))
(DTypeSig false "unqualDecl" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DFunDef" (PVar "p") (PVar "n") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "p")) (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))) (EVar "site")) (EVar "bid")))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DProp" (PVar "p") (PVar "n") (PVar "params") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "p")) (EVar "n")) (EVar "params")) (EVar "loc")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DTest" (PVar "p") (PVar "n") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "p")) (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DLetGroup" (PVar "p") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "p")) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualLetBind") (EVar "ctx"))) (EVar "binds"))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PAs "d" (PRec "DInterface" ((rf "supers" None) (rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "supers" (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualSuper") (EVar "ctx"))) (EVar "supers"))) (fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualIfaceMethod") (EVar "ctx"))) (EVar "methods"))))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PAs "d" (PRec "DImpl" ((rf "iface" (PVar "n")) (rf "reqs" None) (rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "iface" (EApp (EApp (EVar "unqualIfaceName") (EVar "ctx")) (EVar "n"))) (fa "reqs" (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualRequire") (EVar "ctx"))) (EVar "reqs"))) (fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualImplMethod") (EVar "ctx"))) (EVar "methods"))))))
(DFunDef false "unqualDecl" ((PVar "ctx") (PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "unqualDecl") (EVar "ctx")) (EVar "inner"))))
(DFunDef false "unqualDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "unqualIfaceMethod" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "unqualIfaceMethod" (PWild (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "unqualIfaceMethod" ((PVar "ctx") (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualClause") (EVar "ctx"))) (EVar "clauses"))))) (EVar "mloc")))
(DTypeSig false "unqualImplMethod" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod"))))
(DFunDef false "unqualImplMethod" ((PVar "ctx") (PCon "ImplMethod" (PVar "nm") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualPat" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "unqualPat" ((PVar "ctx") (PVar "p")) (EApp (EApp (EVar "unqualPatHead") (EVar "ctx")) (EApp (EApp (EApp (EVar "fillPatNode") (EApp (EVar "headOrigin") (EFieldAccess (EVar "ctx") "acReference"))) (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "p"))))
(DTypeSig false "unqualPatHead" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "unqualPatHead" ((PVar "ctx") (PCon "PCon" (PVar "c") (PVar "o") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "c"))) (EVar "o")) (EVar "ps")))
(DFunDef false "unqualPatHead" ((PVar "ctx") (PCon "PRec" (PVar "c") (PVar "o") (PVar "fs") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "c"))) (EVar "o")) (EVar "fs")) (EVar "rest")))
(DFunDef false "unqualPatHead" (PWild (PVar "p")) (EVar "p"))
(DTypeSig false "unqualExpr" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "unqualExpr" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "ELit") (EVar "l")))
(DFunDef false "unqualExpr" (PWild (PCon "ENumLit" (PVar "n") (PVar "d") (PVar "lx"))) (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "d")) (EVar "lx")))
(DFunDef false "unqualExpr" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "d") (PVar "lx"))) (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "d")) (EVar "lx")))
(DFunDef false "unqualExpr" (PWild (PCon "EMethodRef" (PVar "m"))) (EApp (EVar "EMethodRef") (EVar "m")))
(DFunDef false "unqualExpr" (PWild (PCon "EDictApp" (PVar "d"))) (EApp (EVar "EDictApp") (EVar "d")))
(DFunDef false "unqualExpr" (PWild (PCon "EMethodAt" (PVar "name") (PVar "r") (PVar "ev"))) (EApp (EApp (EApp (EVar "EMethodAt") (EVar "name")) (EVar "r")) (EVar "ev")))
(DFunDef false "unqualExpr" (PWild (PCon "EDictAt" (PVar "name") (PVar "r") (PVar "ev"))) (EApp (EApp (EApp (EVar "EDictAt") (EVar "name")) (EVar "r")) (EVar "ev")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EVarAt" (PVar "n") (PVar "a"))) (EApp (EApp (EVar "EVarAt") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "n"))) (EVar "a")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ERef" (PVar "n") (PVar "r"))) (EApp (EApp (EVar "ERef") (EApp (EApp (EVar "unqualCtor") (EVar "ctx")) (EVar "n"))) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EVar" (PVar "n"))) (EApp (EApp (EVar "unqualCtorOcc") (EVar "ctx")) (EVar "n")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "f"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "x"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "ELam") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e1"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e2"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualLetBind") (EVar "ctx"))) (EVar "binds"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualArm") (EVar "ctx"))) (EVar "arms"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EApp (EVar "EIf") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "c"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "t"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "el"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "a"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "b"))) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EUnOp" (PVar "op") (PVar "a") (PVar "r"))) (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "a"))) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "a"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "b"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EFieldAccess" (PVar "e0") (PVar "f") (PVar "r"))) (EApp (EApp (EApp (EVar "EFieldAccess") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EVar "f")) (EVar "r")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ETuple" (PVar "es"))) (EApp (EVar "ETuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EListLit" (PVar "es"))) (EApp (EVar "EListLit") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "EArrayLit") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeList") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "lo"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeArray") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "lo"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "ESlice") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "lo"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EApp (EApp (EVar "EIndex") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "i"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EVar "t")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))) (EVar "t")))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EVar "unqualStmts") (EVar "ctx")) (EVar "stmts"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EVar "unqualStmts") (EVar "ctx")) (EVar "stmts"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualInterp") (EVar "ctx"))) (EVar "parts"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualGuardArm") (EVar "ctx"))) (EVar "arms"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PAs "e" (POr (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild)))) (EApp (EApp (EVar "unqualRecordHead") (EVar "ctx")) (EApp (EApp (EApp (EVar "fillRecordNode") (EApp (EVar "headOrigin") (EFieldAccess (EVar "ctx") "acReference"))) (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "e"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "EMapLit") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualKv") (EVar "ctx"))) (EVar "kvs"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "ESetLit") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EApp (EApp (EVar "EAsPat") (EVar "x")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e0"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EOrPat" (PVar "es"))) (EApp (EVar "EOrPat") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualExpr") (EVar "ctx"))) (EVar "es"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ESection" (PVar "s"))) (EApp (EVar "ESection") (EApp (EApp (EVar "unqualSection") (EVar "ctx")) (EVar "s"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualExpr" ((PVar "ctx") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualLetBind" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "unqualLetBind" ((PVar "ctx") (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualClause") (EVar "ctx"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "unqualClause" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "unqualClause" ((PVar "ctx") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "FunClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualPat") (EVar "ctx"))) (EVar "pats"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualArm" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Arm") (TyCon "Arm"))))
(DFunDef false "unqualArm" ((PVar "ctx") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualGuard") (EVar "ctx"))) (EVar "gs"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualGuard" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Guard") (TyCon "Guard"))))
(DFunDef false "unqualGuard" ((PVar "ctx") (PCon "GBool" (PVar "e"))) (EApp (EVar "GBool") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualGuard" ((PVar "ctx") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualGuardArm" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))
(DFunDef false "unqualGuardArm" ((PVar "ctx") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "GuardArm") (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualGuard") (EVar "ctx"))) (EVar "gs"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "body"))))
(DTypeSig false "unqualStmts" (TyFun (TyCon "AliasCtx") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "unqualStmts" ((PVar "ctx") (PVar "stmts")) (EApp (EApp (EMethodRef "map") (EApp (EVar "unqualStmt") (EVar "ctx"))) (EVar "stmts")))
(DTypeSig false "unqualStmt" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoExpr" (PVar "e"))) (EApp (EVar "DoExpr") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "DoBind") (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "unqualPat") (EVar "ctx")) (EVar "p"))) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))) (EVar "site")))
(DFunDef false "unqualStmt" ((PVar "ctx") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "DoAssign") (EVar "x")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualInterp" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "InterpPart") (TyCon "InterpPart"))))
(DFunDef false "unqualInterp" (PWild (PCon "InterpStr" (PVar "s"))) (EApp (EVar "InterpStr") (EVar "s")))
(DFunDef false "unqualInterp" ((PVar "ctx") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))))
(DTypeSig false "unqualRecordHead" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "unqualRecordHead" ((PVar "ctx") (PCon "ERecordCreate" (PVar "n") (PVar "o") (PVar "fs"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EVar "o")) (EVar "fs")))
(DFunDef false "unqualRecordHead" ((PVar "ctx") (PCon "EVariantUpdate" (PVar "n") (PVar "o") (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EApp (EApp (EVar "unqualHead") (EVar "ctx")) (EVar "n"))) (EVar "o")) (EVar "e")) (EVar "fs")))
(DFunDef false "unqualRecordHead" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "unqualKv" (TyFun (TyCon "AliasCtx") (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "unqualKv" ((PVar "ctx") (PTuple (PVar "k") (PVar "v"))) (ETuple (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "k")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "v"))))
(DTypeSig false "unqualSection" (TyFun (TyCon "AliasCtx") (TyFun (TyCon "Section") (TyCon "Section"))))
(DFunDef false "unqualSection" (PWild (PCon "SecBare" (PVar "op") (PVar "at"))) (EApp (EApp (EVar "SecBare") (EVar "op")) (EVar "at")))
(DFunDef false "unqualSection" ((PVar "ctx") (PCon "SecRight" (PVar "op") (PVar "e") (PVar "at"))) (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))) (EVar "at")))
(DFunDef false "unqualSection" ((PVar "ctx") (PCon "SecLeft" (PVar "e") (PVar "op") (PVar "at"))) (EApp (EApp (EApp (EVar "SecLeft") (EApp (EApp (EVar "unqualExpr") (EVar "ctx")) (EVar "e"))) (EVar "op")) (EVar "at")))
(DTypeSig true "stampDeclOrigins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "stampDeclOrigins" ((PVar "mid") (PVar "decls")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampDeclOrigin") (EVar "mid"))) (EVar "decls")))
(DTypeSig false "stampDeclOrigin" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DData" ((rf "dataOrigin" (PVar "o"))) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DNewtype" ((rf "newtypeOrigin" (PVar "o"))) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasOrigin" (PVar "o"))) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" (PVar "o"))) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "ifaceOrigin" (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))))))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PCon "DEffect" (PVar "pub") (PVar "n") (PVar "dom") (PVar "axes") (PVar "o") (PVar "l"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "pub")) (EVar "n")) (EVar "dom")) (EVar "axes")) (EApp (EApp (EVar "fillDeclOrigin") (EVar "mid")) (EVar "o"))) (EVar "l")))
(DFunDef false "stampDeclOrigin" ((PVar "mid") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDeclOrigin") (EVar "mid")) (EVar "d"))))
(DFunDef false "stampDeclOrigin" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DUse" PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DImpl" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "fillDeclOrigin" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))
(DFunDef false "fillDeclOrigin" ((PVar "mid") (PCon "OriginUnresolved")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EVar "OriginUnresolved") (EApp (EVar "OriginModule") (EVar "mid"))))
(DFunDef false "fillDeclOrigin" (PWild (PCon "OriginBuiltin")) (EVar "OriginBuiltin"))
(DFunDef false "fillDeclOrigin" (PWild (PAs "o" (PCon "OriginModule" PWild))) (EVar "o"))
(DTypeSig true "mapOriginsInDecl" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "mapOriginsInDecl" ((PVar "fTy") (PVar "fIface") (PVar "d")) (EApp (EApp (EVar "mapIfaceOccDeclLocal") (EVar "fIface")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyInDecl") (EApp (EApp (EVar "mapOriginsInTy") (EVar "fTy")) (EVar "fIface"))) (EVar "d")))))
(DTypeSig false "mapOriginsInTy" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "mapOriginsInTy" ((PVar "fTy") (PVar "fIface") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EVar "fTy") (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapConstraintOcc") (EVar "fIface"))) (EVar "cs"))) (EVar "t"))))
(DFunDef false "mapOriginsInTy" ((PVar "fTy") PWild (PVar "t")) (EApp (EVar "fTy") (EVar "t")))
(DTypeSig false "mapConstraintOcc" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Constraint") (TyCon "Constraint"))))
(DFunDef false "mapConstraintOcc" ((PVar "f") (PAs "c" (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o"))) false))) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "constraintOrigin"))) (EVar "n")) (EVar "o"))))))
(DTypeSig false "mapSuperOcc" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Super") (TyCon "Super"))))
(DFunDef false "mapSuperOcc" ((PVar "f") (PAs "s" (PRec "Super" ((rf "superHead" (PVar "n")) (rf "superOrigin" (PVar "o"))) false))) (EVariantUpdate "Super" (EVar "s") ((fa "superOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "superOrigin"))) (EVar "n")) (EVar "o"))))))
(DTypeSig false "mapRequireOcc" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Require") (TyCon "Require"))))
(DFunDef false "mapRequireOcc" ((PVar "f") (PAs "r" (PRec "Require" ((rf "requireHead" (PVar "n")) (rf "requireOrigin" (PVar "o"))) false))) (EVariantUpdate "Require" (EVar "r") ((fa "requireOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "requireOrigin"))) (EVar "n")) (EVar "o"))))))
(DTypeSig false "mapIfaceOccDeclLocal" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "mapIfaceOccDeclLocal" ((PVar "f") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild) (rf "supers" None)) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "supers" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapSuperOcc") (EVar "f"))) (EVar "supers"))))))
(DFunDef false "mapIfaceOccDeclLocal" ((PVar "f") (PAs "d" (PRec "DImpl" ((rf "implOrigin" (PVar "o")) (rf "iface" (PVar "n")) (rf "reqs" None)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "implOrigin" (EApp (EApp (EApp (EVar "f") (ELit (LString "implOrigin"))) (EVar "n")) (EVar "o"))) (fa "reqs" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapRequireOcc") (EVar "f"))) (EVar "reqs"))))))
(DFunDef false "mapIfaceOccDeclLocal" ((PVar "f") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "mapIfaceOccDeclLocal") (EVar "f")) (EVar "d"))))
(DFunDef false "mapIfaceOccDeclLocal" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "fillIfaceOccOrigin" (TyFun (TyCon "ScopeAnswer") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))))
(DFunDef false "fillIfaceOccOrigin" ((PVar "answer") PWild (PVar "n") (PVar "o")) (EApp (EApp (EApp (EVar "headOrigin") (EApp (EVar "answer") (EVar "NsIface"))) (EVar "n")) (EVar "o")))
(DTypeSig true "stampGraphTyOrigins" (TyFun (TyFun (TyCon "String") (TyCon "ScopeAnswer")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "stampGraphTyOrigins" ((PVar "answer") (PVar "coreDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "typecheck.drive")))) (DoLet false true (PVar "stamp") (ELam ((PVar "mid")) (ELam ((PVar "prog")) (EApp (EApp (EApp (EVar "stampOneModule") (EVar "mid")) (EApp (EVar "answer") (EVar "mid"))) (EVar "prog"))))) (DoExpr (ETuple (EApp (EApp (EVar "stamp") (ELit (LString "core"))) (EVar "coreDecls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "fst") (EVar "m")) (EApp (EApp (EVar "stamp") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "snd") (EVar "m")))))) (EVar "modules"))))))
(DTypeSig false "stampOneModule" (TyFun (TyCon "String") (TyFun (TyCon "ScopeAnswer") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "stampOneModule" ((PVar "mid") (PVar "answer") (PVar "prog")) (EApp (EApp (EApp (EVar "stampTyOriginsWith") (EApp (EVar "answer") (EVar "NsCtor"))) (EVar "answer")) (EApp (EApp (EVar "stampDeclOrigins") (EVar "mid")) (EVar "prog"))))
