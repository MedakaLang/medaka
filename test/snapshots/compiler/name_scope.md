# META
source_lines=523
stages=DESUGAR,MARK
# SOURCE
-- The binding of every value-namespace name one module writes, bare or
-- alias-qualified, by scope alone.  A bare name is answered by the module's own
-- top level, its explicit imports, its wildcard imports and the prelude,
-- innermost first (docs/spec/SHADOW-SEMANTICS.md, clauses L2 to L4); an
-- alias-qualified spelling `A.n` by the export surfaces of every import aliased
-- `A` (L10).  No type, impl, constraint or syntactic position takes part, so the
-- answer needs nothing above the frontend.  Local binders (rung 1) belong to the
-- consumer's own walk and are not represented here.
--
-- A declaration is identified by its namespace, its declaring module and the
-- name it is declared under there, so one declaration reached through two import
-- paths is one binding, and two declarations at one rung are an ambiguity.  The
-- module being scoped is told its own key and names its own declarations under
-- it; no import can reach them.

import frontend.ast.{
  Decl(..),
  ExternDecl(..),
  Ident(..),
  IfaceMethod(..),
  LetBind(..),
  Loc(..),
  Ns(..),
  TyConOrigin(..),
  UseMember(..),
  UsePath(..),
  mkIdent,
  useMemberLoc,
  useMemberLocal,
  useMemberOrigin,
}
import frontend.visibility.{
  ModuleExports,
  ValueDecl(..),
  useModId,
  valueDeclsByName,
}
import list.{last}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
import support.util.{dedup, listLen, orElseOpt, reverseL, splitOnChar}

-- The rungs a module-level binding can come from, innermost first, and the
-- source of an alias-qualified binding.
public export data NameRung =
  | RungOwn
  | RungExplicit
  | RungWild
  | RungPrelude
  -- Not a ladder rung: a dotted spelling `A.n` is never bare, nothing shadows
  -- it, and only the surfaces of the imports aliased `A` answer it (L10).
  | RungQualified
  deriving (Eq, Debug)

-- What a name denotes: the one declaration of the innermost rung that binds
-- it, or every distinct declaration that rung binds it to.  A declaration is a
-- value (`Ident NsValue`) or an interface method (`Ident NsMethod`) by its
-- declaring module and declared name; one module cannot declare a method name
-- twice, so the pair identifies a method without its interface.
public export data NameBinding =
  | Bound NameRung Ident
  | Ambiguous NameRung (List Ident)
  deriving (Eq, Debug)

-- One import declaration of the module with the export surface of the module
-- it names.
public export data ImportedSurface = ImportedSurface Decl ModuleExports

-- The surfaces of one import declaration of a module, through [lookup] of the
-- module id it names (`core` answers with the prelude's surface); an attributed
-- import is read through its attribute and a module [lookup] cannot find
-- contributes none.
export
importedSurfaces : (String -> Option ModuleExports) ->
  Decl ->
  List ImportedSurface
importedSurfaces lookup (DAttrib _ d) = importedSurfaces lookup d
importedSurfaces lookup (d@(DUse _ path _)) = match lookup (useModId path)
  Some exp => [ImportedSurface d exp]
  None => []
importedSurfaces _ _ = []

-- A name bound twice where the ladder allows only one: an explicit import of a
-- name the module declares (rungs own and explicit, at the import member), or
-- an interface method and a top-level binding of one module (rungs own and own,
-- at the later declaration).
public export data NameCollision = NameCollision {
  ncName : String,
  ncRungs : (NameRung, NameRung),
  ncLoc : Option Loc,
}

-- `scBound` holds rungs 2 to 4; `scPrelude` holds the prelude bindings prepared
-- for this scope. `scImporters` holds, for a name an import answers, the importing
-- module of each declaration that rung binds it to, in import order.
-- `scAliases` holds, for each module alias, the surface of every import under
-- it, in import order; a dotted spelling is answered from it when asked, so a
-- scope whose consumer asks for none pays only for the table.
export data NameScope = NameScope {
  scBound : OrdMap NameBinding,
  scImporters : OrdMap (List String),
  scCollisions : List NameCollision,
  scPrelude : OrdMap NameBinding,
  scAliases : OrdMap (List AliasSurface),
}

-- The value declarations of one import under a module alias, by exported name,
-- with the module it names.
data AliasSurface = AliasSurface {
  asModule : String,
  asDecls : OrdMap (List ValueDecl),
}

-- One name an import binds, with the declarations it denotes there.
data ImportBind = ImportBind {
  ibName : String,
  ibRung : NameRung,
  ibTargets : List Ident,
  ibLoc : Loc,
  ibModule : String,
}

-- A declaration an import brings, with the importing module.  Built with record
-- syntax and read with `.field`: eval represents positional and record
-- construction differently, so one form per type.
data Brought = Brought { brTarget : Ident, brModule : String }

-- A name an import rung binds, with the declarations it denotes there.
data RungRow = RungRow { rrName : String, rrBrought : List Brought }

-- The part of a scope that depends on the prelude's surface alone: its
-- bare-name bindings.  A caller scoping several modules against one prelude
-- builds it once.
export data PreludeNames = PreludeNames { pnBindings : OrdMap NameBinding }

export
preludeNamesOf : ModuleExports -> PreludeNames
preludeNamesOf prelude = PreludeNames { pnBindings = preludeBindings prelude }

-- The scope of the module keyed [key] from its declarations, its import
-- declarations with the surfaces they name, and the prelude's surface.  [key]
-- is the key every stage after the loader names the module by, and is not `""`.
export
nameScopeOf : String ->
  List Decl ->
  List ImportedSurface ->
  ModuleExports ->
  NameScope
nameScopeOf key prog surfaces prelude =
  nameScopeWith key (preludeNamesOf prelude) prog surfaces

-- `nameScopeOf` against prelude tables built by `preludeNamesOf`.
export
nameScopeWith : String ->
  PreludeNames ->
  List Decl ->
  List ImportedSurface ->
  NameScope
nameScopeWith key prelude prog surfaces =
  let walk = ownWalkOf prog
  let own = ownBindings key walk
  let binds = flatMap surfaceBinds surfaces
  let explicit = rungTargets RungExplicit binds
  let wild = rungTargets RungWild binds
  -- Each inner rung is inserted over the outer one, so it answers.
  let imported =
    fold
      (insertRung RungExplicit)
      (fold (insertRung RungWild) omEmpty wild)
      explicit
  let bound = fold (m (n, b) => omInsert n b m) imported own
  let importers =
    fold insertImporters (fold insertImporters omEmpty wild) explicit
  NameScope {
    scBound = bound,
    scImporters = importers,
    scCollisions = ownCollisionsOf walk ++ importClashes bound binds,
    scPrelude = prelude.pnBindings,
    scAliases = fold insertAlias omEmpty surfaces,
  }

-- The collisions among the module's own declarations alone: `nameScopeOf`'s
-- `scopeCollisions` for a module with no imports, without the prelude tables.
export
ownCollisions : List Decl -> List NameCollision
ownCollisions prog = ownCollisionsOf (ownWalkOf prog)

-- The binding of bare [n], if any rung binds it.
export
bareBinding : NameScope -> String -> Option NameBinding
bareBinding scope n = match omLookup n scope.scBound
  Some b => Some b
  None => omLookup n scope.scPrelude

-- The binding of the alias-qualified spelling [q], written `A.n` as the
-- occurrence holds it: every distinct declaration the surfaces of the imports
-- aliased `A` bind `n` to, or `None` when none binds it.
export
qualifiedBinding : NameScope -> String -> Option NameBinding
qualifiedBinding scope q = match qualifiedBrought scope q
  [] => None
  ts => Some (rungBinding RungQualified ts)

-- The binding of [spelling] as an occurrence holds it, bare or dotted.  A bare
-- name and a dotted spelling never share a key, so at most one of the two
-- answers.
export
occurrenceBinding : NameScope -> String -> Option NameBinding
occurrenceBinding scope spelling = match bareBinding scope spelling
  Some b => Some b
  None => qualifiedBinding scope spelling

-- Every collision in the module, the duplicate declarations first and then the
-- explicit imports of an own name, each in source order.
export
scopeCollisions : NameScope -> List NameCollision
scopeCollisions scope = scope.scCollisions

-- The importing module of each declaration [n] denotes, in import order, when
-- an import answers it; empty when the module or the prelude does.  For a
-- dotted spelling `A.n` it is every import aliased `A` whose surface binds `n`,
-- once each.
export
bindingImporters : NameScope -> String -> List String
bindingImporters scope n = match omLookup n scope.scBound
  Some (Bound RungOwn _) => []
  Some (Ambiguous RungOwn _) => []
  Some _ => optionOr [] (omLookup n scope.scImporters)
  None => qualifiedImporters scope n

-- The module of each import under the alias of [q] whose surface binds its
-- name, in import order, without repeats.
qualifiedImporters : NameScope -> String -> List String
qualifiedImporters scope q = match splitOnChar '.' q
  [a, n] =>
    dedup
      (map
        (s => s.asModule)
        (filter
          (s => omHasKey n s.asDecls)
          (optionOr [] (omLookup a scope.scAliases))))
  _ => []

-- ── rung 2: the module's own declarations ──────────────────────────────────

-- The own binding of every name the module declares, under [key]; a name
-- declared both as an interface method and as a top-level binding is an
-- ambiguity of the two.
ownBindings : String -> OwnWalk -> List (String, NameBinding)
ownBindings key walk =
  let clashed = fold (m c => omInsert c.ocName c m) omEmpty walk.owClashes
  let bindingOf b = match omLookup b.bdName clashed
    Some c => (
      b.bdName,
      Ambiguous RungOwn [
        ownIdent key c.ocFirst b.bdName,
        ownIdent key c.ocSecond b.bdName,
      ],
    )
    None => (b.bdName, Bound RungOwn (ownIdent key b.bdNs b.bdName))
  map bindingOf (reverseL walk.owOrder)

-- The identity of a declaration of the module keyed [key].  The key names a
-- loaded module or a single file, never `""`, which no identity carries.
ownIdent : String -> Ns -> String -> Ident
ownIdent key ns n =
  optionOrPanic
    "name_scope: the module key is empty"
    (mkIdent ns (OriginModule key) n)

-- The collisions among the module's own declarations, in source order.
ownCollisionsOf : OwnWalk -> List NameCollision
ownCollisionsOf walk =
  map
    (c => NameCollision {
      ncName = c.ocName,
      ncRungs = (RungOwn, RungOwn),
      ncLoc = c.ocLoc,
    })
    (reverseL walk.owClashes)

-- Each name's first declaration, by name and in source order, and the
-- collisions found so far, latest first.
data OwnWalk = OwnWalk {
  owFirst : OrdMap Binder,
  owOrder : List Binder,
  owClashes : List OwnClash,
}

-- A name declared as both a value and an interface method, with the namespace
-- of its first declaration and of the clashing one.  Record form only (see
-- Brought).
data OwnClash = OwnClash {
  ocName : String,
  ocFirst : Ns,
  ocSecond : Ns,
  ocLoc : Option Loc,
}

-- One name a declaration binds, with its namespace and span.  Record form only
-- (see Brought).
data Binder = Binder { bdName : String, bdNs : Ns, bdLoc : Option Loc }

ownWalkOf : List Decl -> OwnWalk
ownWalkOf prog = fold ownStep emptyOwnWalk (flatMap declBinders prog)

emptyOwnWalk : OwnWalk
emptyOwnWalk = OwnWalk { owFirst = omEmpty, owOrder = [], owClashes = [] }

ownStep : OwnWalk -> Binder -> OwnWalk
ownStep walk b =
  let n = b.bdName
  let l = b.bdLoc
  match omLookup n walk.owFirst
    None => { walk |
      owFirst = omInsert n b walk.owFirst,
      owOrder = b :: walk.owOrder,
    }
    Some prior =>
      if prior.bdNs /= b.bdNs && not (anyClash n walk.owClashes) then
        -- The later declaration's span, else the earlier one's: an interface
        -- method parsed without a span still reports at a real declaration.
        let clash = OwnClash {
          ocName = n,
          ocFirst = prior.bdNs,
          ocSecond = b.bdNs,
          ocLoc = orElse l prior.bdLoc,
        }
        { walk | owClashes = clash :: walk.owClashes }
      else
        walk

anyClash : String -> List OwnClash -> Bool
anyClash n clashes = any (c => c.ocName == n) clashes

-- The names one top-level declaration binds, each with its namespace and span.
-- A signature counts as a declaration of its name, so a signature without a
-- body still keeps an import from answering for it.
declBinders : Decl -> List Binder
declBinders (DFunDef _ n _ _ loc _) = [ownValue n (Some loc)]
declBinders (DTypeSig _ n _ loc) = [ownValue n (Some loc)]
declBinders (DExtern ed) = [ownValue ed.edName (Some ed.edLoc)]
declBinders (DLetGroup _ binds) = map letBinder binds
declBinders (DInterface { methods, ifaceNameLoc, ... }) =
  map (methodBinder ifaceNameLoc) methods
declBinders (DAttrib _ d) = declBinders d
declBinders _ = []

ownValue : String -> Option Loc -> Binder
ownValue n l = Binder { bdName = n, bdNs = NsValue, bdLoc = l }

letBinder : LetBind -> Binder
letBinder (LetBind n _ loc _) = ownValue n (Some loc)

methodBinder : Option Loc -> IfaceMethod -> Binder
methodBinder nameLoc (IfaceMethod m _ _ loc) = Binder {
  bdName = m,
  bdNs = NsMethod,
  bdLoc = orElseOpt loc nameLoc,
}

-- ── rungs 3 and 4: explicit and wildcard imports ───────────────────────────

-- The names one import declaration binds.  A member list and a single dotted
-- name bind at the explicit rung, a wildcard at the wildcard rung; a module
-- alias and a bare module import bind no bare name.  A member that names no
-- exported value (a type, a constructor, an interface) binds no value here.
surfaceBinds : ImportedSurface -> List ImportBind
surfaceBinds (ImportedSurface (DAttrib _ d) exp) =
  surfaceBinds (ImportedSurface d exp)
surfaceBinds (ImportedSurface (DUse _ (UseAlias _ _) _) _) = []
surfaceBinds (ImportedSurface (DUse _ path useLoc) exp) =
  let decls = valueDeclsByName exp
  let mid = useModId path
  let bindAt rung local origin loc = match omLookup origin decls
    Some ds => match filterMap classify ds
      [] => []
      ts => [
        ImportBind {
          ibName = local,
          ibRung = rung,
          ibTargets = ts,
          ibLoc = loc,
          ibModule = mid,
        },
      ]
    None => []
  match path
    UseGroup _ members =>
      flatMap
        (m =>
          bindAt
            RungExplicit
            (useMemberLocal m)
            (useMemberOrigin m)
            (useMemberLoc m))
        members
    UseName ns => match (listLen ns > 1, last ns)
      (True, Some n) => bindAt RungExplicit n n useLoc
      _ => []
    UseWild _ => flatMap (v => bindAt RungWild v v useLoc) (dedup exp.expValues)
    UseAlias _ _ => []
surfaceBinds _ = []

-- The identity a declaration row denotes, by the namespace its declaring module
-- gave it: the surface that carries the row is not consulted, so a method
-- re-exported without its interface is still a method.  A row whose module is
-- `""` denotes none.
classify : ValueDecl -> Option Ident
classify d = match d.vdNs
  NsMethod => mkIdent NsMethod (OriginModule d.vdModule) d.vdName
  _ => mkIdent NsValue (OriginModule d.vdModule) d.vdName

-- Every name the imports of [rung] bind, in first-binding order, with its
-- distinct declarations and the importing module that first brought each.
rungTargets : NameRung -> List ImportBind -> List RungRow
rungTargets rung binds =
  let (m, order) =
    fold
      (acc b => if b.ibRung == rung then addBind acc b else acc)
      (omEmpty, [])
      binds
  map (n => RungRow n (targetsOf n m)) (reverseL order)

addBind : (OrdMap (List Brought), List String) ->
  ImportBind ->
  (OrdMap (List Brought), List String)
addBind (m, order) b = match omLookup b.ibName m
  Some known => (
    omInsert b.ibName (bringNew known b.ibModule b.ibTargets) m,
    order,
  )
  None => (
    omInsert b.ibName (bringNew [] b.ibModule b.ibTargets) m,
    b.ibName :: order,
  )

-- [known] followed by each of [ts] that it does not already hold, brought by
-- [mid].
bringNew : List Brought -> String -> List Ident -> List Brought
bringNew known mid ts =
  known
    ++ map
      (t => Brought { brTarget = t, brModule = mid })
      (filter (t => not (any (p => p.brTarget == t) known)) ts)

targetsOf : String -> OrdMap (List Brought) -> List Brought
targetsOf n m = optionOr [] (omLookup n m)

insertRung : NameRung -> OrdMap NameBinding -> RungRow -> OrdMap NameBinding
insertRung rung m (RungRow n ts) = omInsert n (rungBinding rung ts) m

insertImporters : OrdMap (List String) -> RungRow -> OrdMap (List String)
insertImporters m (RungRow n ts) = omInsert n (map (b => b.brModule) ts) m

rungBinding : NameRung -> List Brought -> NameBinding
rungBinding rung [b] = Bound rung b.brTarget
rungBinding rung ts = Ambiguous rung (map (b => b.brTarget) ts)

-- An explicit import of a name the module declares, at the import member.
importClashes : OrdMap NameBinding -> List ImportBind -> List NameCollision
importClashes bound binds =
  flatMap
    (b => match (b.ibRung, omLookup b.ibName bound, b.ibTargets)
      (RungExplicit, Some (Bound RungOwn _), _ :: _) => [ownClash b]
      (RungExplicit, Some (Ambiguous RungOwn (_ :: _)), _ :: _) => [ownClash b]
      _ => [])
    binds

ownClash : ImportBind -> NameCollision
ownClash b = NameCollision {
  ncName = b.ibName,
  ncRungs = (RungOwn, RungExplicit),
  ncLoc = Some b.ibLoc,
}

-- ── alias-qualified spellings ──────────────────────────────────────────────

-- [m] with the surface of [s] appended under its alias, if [s] is an alias
-- import.
insertAlias : OrdMap (List AliasSurface) ->
  ImportedSurface ->
  OrdMap (List AliasSurface)
insertAlias m (ImportedSurface (DAttrib _ d) exp) =
  insertAlias m (ImportedSurface d exp)
insertAlias m (ImportedSurface (DUse _ (path@(UseAlias _ a)) _) exp) =
  let surface = AliasSurface {
    asModule = useModId path,
    asDecls = valueDeclsByName exp,
  }
  omInsert a (optionOr [] (omLookup a m) ++ [surface]) m
insertAlias m _ = m

-- Every distinct declaration the surfaces under the alias of [q] bind its name
-- to, each with the module of the first import that brought it.  An alias is
-- one identifier and a value name has no dot, so [q] splits at its one dot.
qualifiedBrought : NameScope -> String -> List Brought
qualifiedBrought scope q = match splitOnChar '.' q
  [a, n] =>
    fold
      (known s =>
        bringNew
          known
          s.asModule
          (filterMap classify (optionOr [] (omLookup n s.asDecls))))
      []
      (optionOr [] (omLookup a scope.scAliases))
  _ => []

-- ── rung 5: the prelude ────────────────────────────────────────────────────

-- The first origin of a prelude name answers; import ambiguity is handled by
-- the separate explicit and wildcard rungs.
preludeBindings : ModuleExports -> OrdMap NameBinding
preludeBindings prelude =
  fold
    (m (n, d) =>
      if omHasKey n m then
        m
      else match classify d
        Some i => omInsert n (Bound RungPrelude i) m
        None => m)
    omEmpty
    prelude.expValueOrigins
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ExternDecl" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "mkIdent" false) (mem "useMemberLoc" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false) (mem "ValueDecl" true) (mem "useModId" false) (mem "valueDeclsByName" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "listLen" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DData Public "NameRung" () ((variant "RungOwn" (ConPos)) (variant "RungExplicit" (ConPos)) (variant "RungWild" (ConPos)) (variant "RungPrelude" (ConPos)) (variant "RungQualified" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameRung")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RungOwn") (PCon "RungOwn")) () (EVar "True")) (arm (PTuple (PCon "RungExplicit") (PCon "RungExplicit")) () (EVar "True")) (arm (PTuple (PCon "RungWild") (PCon "RungWild")) () (EVar "True")) (arm (PTuple (PCon "RungPrelude") (PCon "RungPrelude")) () (EVar "True")) (arm (PTuple (PCon "RungQualified") (PCon "RungQualified")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameRung")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RungOwn") () (ELit (LString "RungOwn"))) (arm (PCon "RungExplicit") () (ELit (LString "RungExplicit"))) (arm (PCon "RungWild") () (ELit (LString "RungWild"))) (arm (PCon "RungPrelude") () (ELit (LString "RungPrelude"))) (arm (PCon "RungQualified") () (ELit (LString "RungQualified")))))))
(DData Public "NameBinding" () ((variant "Bound" (ConPos (TyCon "NameRung") (TyCon "Ident"))) (variant "Ambiguous" (ConPos (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident"))))) ())
(DImpl true "Eq" ((TyCon "NameBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Bound" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Ambiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Bound ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ambiguous ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ImportedSurface" () ((variant "ImportedSurface" (ConPos (TyCon "Decl") (TyCon "ModuleExports")))) ())
(DTypeSig true "importedSurfaces" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImportedSurface")))))
(DFunDef false "importedSurfaces" ((PVar "lookup") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importedSurfaces") (EVar "lookup")) (EVar "d")))
(DFunDef false "importedSurfaces" ((PVar "lookup") (PAs "d" (PCon "DUse" PWild (PVar "path") PWild))) (EMatch (EApp (EVar "lookup") (EApp (EVar "useModId") (EVar "path"))) (arm (PCon "Some" (PVar "exp")) () (EListLit (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importedSurfaces" (PWild PWild) (EListLit))
(DData Public "NameCollision" () ((variant "NameCollision" (ConNamed (field "ncName" (TyCon "String")) (field "ncRungs" (TyTuple (TyCon "NameRung") (TyCon "NameRung"))) (field "ncLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Abstract "NameScope" () ((variant "NameScope" (ConNamed (field "scBound" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "scImporters" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "scCollisions" (TyApp (TyCon "List") (TyCon "NameCollision"))) (field "scPrelude" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "scAliases" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))))))) ())
(DData Private "AliasSurface" () ((variant "AliasSurface" (ConNamed (field "asModule" (TyCon "String")) (field "asDecls" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ValueDecl"))))))) ())
(DData Private "ImportBind" () ((variant "ImportBind" (ConNamed (field "ibName" (TyCon "String")) (field "ibRung" (TyCon "NameRung")) (field "ibTargets" (TyApp (TyCon "List") (TyCon "Ident"))) (field "ibLoc" (TyCon "Loc")) (field "ibModule" (TyCon "String"))))) ())
(DData Private "Brought" () ((variant "Brought" (ConNamed (field "brTarget" (TyCon "Ident")) (field "brModule" (TyCon "String"))))) ())
(DData Private "RungRow" () ((variant "RungRow" (ConNamed (field "rrName" (TyCon "String")) (field "rrBrought" (TyApp (TyCon "List") (TyCon "Brought")))))) ())
(DData Abstract "PreludeNames" () ((variant "PreludeNames" (ConNamed (field "pnBindings" (TyApp (TyCon "OrdMap") (TyCon "NameBinding")))))) ())
(DTypeSig true "preludeNamesOf" (TyFun (TyCon "ModuleExports") (TyCon "PreludeNames")))
(DFunDef false "preludeNamesOf" ((PVar "prelude")) (ERecordCreate "PreludeNames" ((fa "pnBindings" (EApp (EVar "preludeBindings") (EVar "prelude"))))))
(DTypeSig true "nameScopeOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyFun (TyCon "ModuleExports") (TyCon "NameScope"))))))
(DFunDef false "nameScopeOf" ((PVar "key") (PVar "prog") (PVar "surfaces") (PVar "prelude")) (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "key")) (EApp (EVar "preludeNamesOf") (EVar "prelude"))) (EVar "prog")) (EVar "surfaces")))
(DTypeSig true "nameScopeWith" (TyFun (TyCon "String") (TyFun (TyCon "PreludeNames") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyCon "NameScope"))))))
(DFunDef false "nameScopeWith" ((PVar "key") (PVar "prelude") (PVar "prog") (PVar "surfaces")) (EBlock (DoLet false false (PVar "walk") (EApp (EVar "ownWalkOf") (EVar "prog"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "ownBindings") (EVar "key")) (EVar "walk"))) (DoLet false false (PVar "binds") (EApp (EApp (EVar "flatMap") (EVar "surfaceBinds")) (EVar "surfaces"))) (DoLet false false (PVar "explicit") (EApp (EApp (EVar "rungTargets") (EVar "RungExplicit")) (EVar "binds"))) (DoLet false false (PVar "wild") (EApp (EApp (EVar "rungTargets") (EVar "RungWild")) (EVar "binds"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "insertRung") (EVar "RungExplicit"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "insertRung") (EVar "RungWild"))) (EVar "omEmpty")) (EVar "wild"))) (EVar "explicit"))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "b"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "b")) (EVar "m")))) (EVar "imported")) (EVar "own"))) (DoLet false false (PVar "importers") (EApp (EApp (EApp (EVar "fold") (EVar "insertImporters")) (EApp (EApp (EApp (EVar "fold") (EVar "insertImporters")) (EVar "omEmpty")) (EVar "wild"))) (EVar "explicit"))) (DoExpr (ERecordCreate "NameScope" ((fa "scBound" (EVar "bound")) (fa "scImporters" (EVar "importers")) (fa "scCollisions" (EBinOp "++" (EApp (EVar "ownCollisionsOf") (EVar "walk")) (EApp (EApp (EVar "importClashes") (EVar "bound")) (EVar "binds")))) (fa "scPrelude" (EFieldAccess (EVar "prelude") "pnBindings")) (fa "scAliases" (EApp (EApp (EApp (EVar "fold") (EVar "insertAlias")) (EVar "omEmpty")) (EVar "surfaces"))))))))
(DTypeSig true "ownCollisions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisions" ((PVar "prog")) (EApp (EVar "ownCollisionsOf") (EApp (EVar "ownWalkOf") (EVar "prog"))))
(DTypeSig true "bareBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "bareBinding" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scPrelude")))))
(DTypeSig true "qualifiedBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "qualifiedBinding" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "qualifiedBrought") (EVar "scope")) (EVar "q")) (arm (PList) () (EVar "None")) (arm (PVar "ts") () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EVar "RungQualified")) (EVar "ts"))))))
(DTypeSig true "occurrenceBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "occurrenceBinding" ((PVar "scope") (PVar "spelling")) (EMatch (EApp (EApp (EVar "bareBinding") (EVar "scope")) (EVar "spelling")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedBinding") (EVar "scope")) (EVar "spelling")))))
(DTypeSig true "scopeCollisions" (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "scopeCollisions" ((PVar "scope")) (EFieldAccess (EVar "scope") "scCollisions"))
(DTypeSig true "bindingImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bindingImporters" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scImporters")))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedImporters") (EVar "scope")) (EVar "n")))))
(DTypeSig false "qualifiedImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "qualifiedImporters" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "asModule"))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "s") "asDecls")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))))) (arm PWild () (EListLit))))
(DTypeSig false "ownBindings" (TyFun (TyCon "String") (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NameBinding"))))))
(DFunDef false "ownBindings" ((PVar "key") (PVar "walk")) (EBlock (DoLet false false (PVar "clashed") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "ocName")) (EVar "c")) (EVar "m")))) (EVar "omEmpty")) (EFieldAccess (EVar "walk") "owClashes"))) (DoLet false true (PVar "bindingOf") (ELam ((PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "bdName")) (EVar "clashed")) (arm (PCon "Some" (PVar "c")) () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Ambiguous") (EVar "RungOwn")) (EListLit (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocFirst")) (EFieldAccess (EVar "b") "bdName")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocSecond")) (EFieldAccess (EVar "b") "bdName")))))) (arm (PCon "None") () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Bound") (EVar "RungOwn")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "b") "bdNs")) (EFieldAccess (EVar "b") "bdName")))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "bindingOf")) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owOrder"))))))
(DTypeSig false "ownIdent" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyCon "Ident")))))
(DFunDef false "ownIdent" ((PVar "key") (PVar "ns") (PVar "n")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "name_scope: the module key is empty"))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "key"))) (EVar "n"))))
(DTypeSig false "ownCollisionsOf" (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisionsOf" ((PVar "walk")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ERecordCreate "NameCollision" ((fa "ncName" (EFieldAccess (EVar "c") "ocName")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungOwn"))) (fa "ncLoc" (EFieldAccess (EVar "c") "ocLoc")))))) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owClashes"))))
(DData Private "OwnWalk" () ((variant "OwnWalk" (ConNamed (field "owFirst" (TyApp (TyCon "OrdMap") (TyCon "Binder"))) (field "owOrder" (TyApp (TyCon "List") (TyCon "Binder"))) (field "owClashes" (TyApp (TyCon "List") (TyCon "OwnClash")))))) ())
(DData Private "OwnClash" () ((variant "OwnClash" (ConNamed (field "ocName" (TyCon "String")) (field "ocFirst" (TyCon "Ns")) (field "ocSecond" (TyCon "Ns")) (field "ocLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Private "Binder" () ((variant "Binder" (ConNamed (field "bdName" (TyCon "String")) (field "bdNs" (TyCon "Ns")) (field "bdLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "ownWalkOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "OwnWalk")))
(DFunDef false "ownWalkOf" ((PVar "prog")) (EApp (EApp (EApp (EVar "fold") (EVar "ownStep")) (EVar "emptyOwnWalk")) (EApp (EApp (EVar "flatMap") (EVar "declBinders")) (EVar "prog"))))
(DTypeSig false "emptyOwnWalk" (TyCon "OwnWalk"))
(DFunDef false "emptyOwnWalk" () (ERecordCreate "OwnWalk" ((fa "owFirst" (EVar "omEmpty")) (fa "owOrder" (EListLit)) (fa "owClashes" (EListLit)))))
(DTypeSig false "ownStep" (TyFun (TyCon "OwnWalk") (TyFun (TyCon "Binder") (TyCon "OwnWalk"))))
(DFunDef false "ownStep" ((PVar "walk") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EVar "b") "bdName")) (DoLet false false (PVar "l") (EFieldAccess (EVar "b") "bdLoc")) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "walk") "owFirst")) (arm (PCon "None") () (ERecordUpdate (EVar "walk") ((fa "owFirst" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "b")) (EFieldAccess (EVar "walk") "owFirst"))) (fa "owOrder" (EBinOp "::" (EVar "b") (EFieldAccess (EVar "walk") "owOrder")))))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "prior") "bdNs") (EFieldAccess (EVar "b") "bdNs")) (EApp (EVar "not") (EApp (EApp (EVar "anyClash") (EVar "n")) (EFieldAccess (EVar "walk") "owClashes")))) (EBlock (DoLet false false (PVar "clash") (ERecordCreate "OwnClash" ((fa "ocName" (EVar "n")) (fa "ocFirst" (EFieldAccess (EVar "prior") "bdNs")) (fa "ocSecond" (EFieldAccess (EVar "b") "bdNs")) (fa "ocLoc" (EApp (EApp (EVar "orElse") (EVar "l")) (EFieldAccess (EVar "prior") "bdLoc")))))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "owClashes" (EBinOp "::" (EVar "clash") (EFieldAccess (EVar "walk") "owClashes"))))))) (EVar "walk")))))))
(DTypeSig false "anyClash" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OwnClash")) (TyCon "Bool"))))
(DFunDef false "anyClash" ((PVar "n") (PVar "clashes")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBinOp "==" (EFieldAccess (EVar "c") "ocName") (EVar "n")))) (EVar "clashes")))
(DTypeSig false "declBinders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "declBinders" ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "loc") PWild)) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DTypeSig" PWild (PVar "n") PWild (PVar "loc"))) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DExtern" (PVar "ed"))) (EListLit (EApp (EApp (EVar "ownValue") (EFieldAccess (EVar "ed") "edName")) (EApp (EVar "Some") (EFieldAccess (EVar "ed") "edLoc")))))
(DFunDef false "declBinders" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (EVar "letBinder")) (EVar "binds")))
(DFunDef false "declBinders" ((PRec "DInterface" ((rf "methods" None) (rf "ifaceNameLoc" None)) true)) (EApp (EApp (EVar "map") (EApp (EVar "methodBinder") (EVar "ifaceNameLoc"))) (EVar "methods")))
(DFunDef false "declBinders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinders") (EVar "d")))
(DFunDef false "declBinders" (PWild) (EListLit))
(DTypeSig false "ownValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Binder"))))
(DFunDef false "ownValue" ((PVar "n") (PVar "l")) (ERecordCreate "Binder" ((fa "bdName" (EVar "n")) (fa "bdNs" (EVar "NsValue")) (fa "bdLoc" (EVar "l")))))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyCon "Binder")))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc"))))
(DTypeSig false "methodBinder" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceMethod") (TyCon "Binder"))))
(DFunDef false "methodBinder" ((PVar "nameLoc") (PCon "IfaceMethod" (PVar "m") PWild PWild (PVar "loc"))) (ERecordCreate "Binder" ((fa "bdName" (EVar "m")) (fa "bdNs" (EVar "NsMethod")) (fa "bdLoc" (EApp (EApp (EVar "orElseOpt") (EVar "loc")) (EVar "nameLoc"))))))
(DTypeSig false "surfaceBinds" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "List") (TyCon "ImportBind"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EVar "surfaceBinds") (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild) PWild)) (EListLit))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "useLoc")) (PVar "exp"))) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "valueDeclsByName") (EVar "exp"))) (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false true (PVar "bindAt") (ELam ((PVar "rung")) (ELam ((PVar "local")) (ELam ((PVar "origin")) (ELam ((PVar "loc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "origin")) (EVar "decls")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EApp (EApp (EVar "filterMap") (EVar "classify")) (EVar "ds")) (arm (PList) () (EListLit)) (arm (PVar "ts") () (EListLit (ERecordCreate "ImportBind" ((fa "ibName" (EVar "local")) (fa "ibRung" (EVar "rung")) (fa "ibTargets" (EVar "ts")) (fa "ibLoc" (EVar "loc")) (fa "ibModule" (EVar "mid")))))))) (arm (PCon "None") () (EListLit)))))))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseGroup" PWild (PVar "members")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "bindAt") (EVar "RungExplicit")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EVar "useMemberOrigin") (EVar "m"))) (EApp (EVar "useMemberLoc") (EVar "m"))))) (EVar "members"))) (arm (PCon "UseName" (PVar "ns")) () (EMatch (ETuple (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "last") (EVar "ns"))) (arm (PTuple (PCon "True") (PCon "Some" (PVar "n"))) () (EApp (EApp (EApp (EApp (EVar "bindAt") (EVar "RungExplicit")) (EVar "n")) (EVar "n")) (EVar "useLoc"))) (arm PWild () (EListLit)))) (arm (PCon "UseWild" PWild) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "bindAt") (EVar "RungWild")) (EVar "v")) (EVar "v")) (EVar "useLoc")))) (EApp (EVar "dedup") (EFieldAccess (EVar "exp") "expValues")))) (arm (PCon "UseAlias" PWild PWild) () (EListLit))))))
(DFunDef false "surfaceBinds" (PWild) (EListLit))
(DTypeSig false "classify" (TyFun (TyCon "ValueDecl") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "classify" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "vdNs") (arm (PCon "NsMethod") () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName"))) (arm PWild () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName")))))
(DTypeSig false "rungTargets" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "RungRow")))))
(DFunDef false "rungTargets" ((PVar "rung") (PVar "binds")) (EBlock (DoLet false false (PTuple (PVar "m") (PVar "order")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "ibRung") (EVar "rung")) (EApp (EApp (EVar "addBind") (EVar "acc")) (EVar "b")) (EVar "acc")))) (ETuple (EVar "omEmpty") (EListLit))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "RungRow") (EVar "n")) (EApp (EApp (EVar "targetsOf") (EVar "n")) (EVar "m"))))) (EApp (EVar "reverseL") (EVar "order"))))))
(DTypeSig false "addBind" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ImportBind") (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "addBind" ((PTuple (PVar "m") (PVar "order")) (PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "m")) (arm (PCon "Some" (PVar "known")) () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EVar "order"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EListLit)) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EBinOp "::" (EFieldAccess (EVar "b") "ibName") (EVar "order"))))))
(DTypeSig false "bringNew" (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "Brought"))))))
(DFunDef false "bringNew" ((PVar "known") (PVar "mid") (PVar "ts")) (EBinOp "++" (EVar "known") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ERecordCreate "Brought" ((fa "brTarget" (EVar "t")) (fa "brModule" (EVar "mid")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "brTarget") (EVar "t")))) (EVar "known"))))) (EVar "ts")))))
(DTypeSig false "targetsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "targetsOf" ((PVar "n") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m"))))
(DTypeSig false "insertRung" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameBinding")) (TyFun (TyCon "RungRow") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))))
(DFunDef false "insertRung" ((PVar "rung") (PVar "m") (PCon "RungRow" (PVar "n") (PVar "ts"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "rungBinding") (EVar "rung")) (EVar "ts"))) (EVar "m")))
(DTypeSig false "insertImporters" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "RungRow") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "insertImporters" ((PVar "m") (PCon "RungRow" (PVar "n") (PVar "ts"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brModule"))) (EVar "ts"))) (EVar "m")))
(DTypeSig false "rungBinding" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyCon "NameBinding"))))
(DFunDef false "rungBinding" ((PVar "rung") (PList (PVar "b"))) (EApp (EApp (EVar "Bound") (EVar "rung")) (EFieldAccess (EVar "b") "brTarget")))
(DFunDef false "rungBinding" ((PVar "rung") (PVar "ts")) (EApp (EApp (EVar "Ambiguous") (EVar "rung")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brTarget"))) (EVar "ts"))))
(DTypeSig false "importClashes" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameBinding")) (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "NameCollision")))))
(DFunDef false "importClashes" ((PVar "bound") (PVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EMatch (ETuple (EFieldAccess (EVar "b") "ibRung") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "bound")) (EFieldAccess (EVar "b") "ibTargets")) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") (PCons PWild PWild))) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm PWild () (EListLit))))) (EVar "binds")))
(DTypeSig false "ownClash" (TyFun (TyCon "ImportBind") (TyCon "NameCollision")))
(DFunDef false "ownClash" ((PVar "b")) (ERecordCreate "NameCollision" ((fa "ncName" (EFieldAccess (EVar "b") "ibName")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungExplicit"))) (fa "ncLoc" (EApp (EVar "Some") (EFieldAccess (EVar "b") "ibLoc"))))))
(DTypeSig false "insertAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))) (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EApp (EVar "insertAlias") (EVar "m")) (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DUse" PWild (PAs "path" (PCon "UseAlias" PWild (PVar "a"))) PWild) (PVar "exp"))) (EBlock (DoLet false false (PVar "surface") (ERecordCreate "AliasSurface" ((fa "asModule" (EApp (EVar "useModId") (EVar "path"))) (fa "asDecls" (EApp (EVar "valueDeclsByName") (EVar "exp")))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "a")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EVar "m"))) (EListLit (EVar "surface")))) (EVar "m")))))
(DFunDef false "insertAlias" ((PVar "m") PWild) (EVar "m"))
(DTypeSig false "qualifiedBrought" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "qualifiedBrought" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "known") (PVar "s")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "s") "asModule")) (EApp (EApp (EVar "filterMap") (EVar "classify")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "s") "asDecls"))))))) (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))) (arm PWild () (EListLit))))
(DTypeSig false "preludeBindings" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))
(DFunDef false "preludeBindings" ((PVar "prelude")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "d"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "m")) (EVar "m") (EMatch (EApp (EVar "classify") (EVar "d")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EVar "i"))) (EVar "m"))) (arm (PCon "None") () (EVar "m")))))) (EVar "omEmpty")) (EFieldAccess (EVar "prelude") "expValueOrigins")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ExternDecl" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "mkIdent" false) (mem "useMemberLoc" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false) (mem "ValueDecl" true) (mem "useModId" false) (mem "valueDeclsByName" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "listLen" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DData Public "NameRung" () ((variant "RungOwn" (ConPos)) (variant "RungExplicit" (ConPos)) (variant "RungWild" (ConPos)) (variant "RungPrelude" (ConPos)) (variant "RungQualified" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameRung")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RungOwn") (PCon "RungOwn")) () (EVar "True")) (arm (PTuple (PCon "RungExplicit") (PCon "RungExplicit")) () (EVar "True")) (arm (PTuple (PCon "RungWild") (PCon "RungWild")) () (EVar "True")) (arm (PTuple (PCon "RungPrelude") (PCon "RungPrelude")) () (EVar "True")) (arm (PTuple (PCon "RungQualified") (PCon "RungQualified")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameRung")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RungOwn") () (ELit (LString "RungOwn"))) (arm (PCon "RungExplicit") () (ELit (LString "RungExplicit"))) (arm (PCon "RungWild") () (ELit (LString "RungWild"))) (arm (PCon "RungPrelude") () (ELit (LString "RungPrelude"))) (arm (PCon "RungQualified") () (ELit (LString "RungQualified")))))))
(DData Public "NameBinding" () ((variant "Bound" (ConPos (TyCon "NameRung") (TyCon "Ident"))) (variant "Ambiguous" (ConPos (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident"))))) ())
(DImpl true "Eq" ((TyCon "NameBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Bound" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Ambiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Bound ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ambiguous ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ImportedSurface" () ((variant "ImportedSurface" (ConPos (TyCon "Decl") (TyCon "ModuleExports")))) ())
(DTypeSig true "importedSurfaces" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImportedSurface")))))
(DFunDef false "importedSurfaces" ((PVar "lookup") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importedSurfaces") (EVar "lookup")) (EVar "d")))
(DFunDef false "importedSurfaces" ((PVar "lookup") (PAs "d" (PCon "DUse" PWild (PVar "path") PWild))) (EMatch (EApp (EVar "lookup") (EApp (EVar "useModId") (EVar "path"))) (arm (PCon "Some" (PVar "exp")) () (EListLit (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importedSurfaces" (PWild PWild) (EListLit))
(DData Public "NameCollision" () ((variant "NameCollision" (ConNamed (field "ncName" (TyCon "String")) (field "ncRungs" (TyTuple (TyCon "NameRung") (TyCon "NameRung"))) (field "ncLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Abstract "NameScope" () ((variant "NameScope" (ConNamed (field "scBound" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "scImporters" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "scCollisions" (TyApp (TyCon "List") (TyCon "NameCollision"))) (field "scPrelude" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "scAliases" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))))))) ())
(DData Private "AliasSurface" () ((variant "AliasSurface" (ConNamed (field "asModule" (TyCon "String")) (field "asDecls" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ValueDecl"))))))) ())
(DData Private "ImportBind" () ((variant "ImportBind" (ConNamed (field "ibName" (TyCon "String")) (field "ibRung" (TyCon "NameRung")) (field "ibTargets" (TyApp (TyCon "List") (TyCon "Ident"))) (field "ibLoc" (TyCon "Loc")) (field "ibModule" (TyCon "String"))))) ())
(DData Private "Brought" () ((variant "Brought" (ConNamed (field "brTarget" (TyCon "Ident")) (field "brModule" (TyCon "String"))))) ())
(DData Private "RungRow" () ((variant "RungRow" (ConNamed (field "rrName" (TyCon "String")) (field "rrBrought" (TyApp (TyCon "List") (TyCon "Brought")))))) ())
(DData Abstract "PreludeNames" () ((variant "PreludeNames" (ConNamed (field "pnBindings" (TyApp (TyCon "OrdMap") (TyCon "NameBinding")))))) ())
(DTypeSig true "preludeNamesOf" (TyFun (TyCon "ModuleExports") (TyCon "PreludeNames")))
(DFunDef false "preludeNamesOf" ((PVar "prelude")) (ERecordCreate "PreludeNames" ((fa "pnBindings" (EApp (EVar "preludeBindings") (EVar "prelude"))))))
(DTypeSig true "nameScopeOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyFun (TyCon "ModuleExports") (TyCon "NameScope"))))))
(DFunDef false "nameScopeOf" ((PVar "key") (PVar "prog") (PVar "surfaces") (PVar "prelude")) (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "key")) (EApp (EVar "preludeNamesOf") (EVar "prelude"))) (EVar "prog")) (EVar "surfaces")))
(DTypeSig true "nameScopeWith" (TyFun (TyCon "String") (TyFun (TyCon "PreludeNames") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyCon "NameScope"))))))
(DFunDef false "nameScopeWith" ((PVar "key") (PVar "prelude") (PVar "prog") (PVar "surfaces")) (EBlock (DoLet false false (PVar "walk") (EApp (EVar "ownWalkOf") (EVar "prog"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "ownBindings") (EVar "key")) (EVar "walk"))) (DoLet false false (PVar "binds") (EApp (EApp (EDictApp "flatMap") (EVar "surfaceBinds")) (EVar "surfaces"))) (DoLet false false (PVar "explicit") (EApp (EApp (EVar "rungTargets") (EVar "RungExplicit")) (EVar "binds"))) (DoLet false false (PVar "wild") (EApp (EApp (EVar "rungTargets") (EVar "RungWild")) (EVar "binds"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "insertRung") (EVar "RungExplicit"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "insertRung") (EVar "RungWild"))) (EVar "omEmpty")) (EVar "wild"))) (EVar "explicit"))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "b"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "b")) (EVar "m")))) (EVar "imported")) (EVar "own"))) (DoLet false false (PVar "importers") (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertImporters")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertImporters")) (EVar "omEmpty")) (EVar "wild"))) (EVar "explicit"))) (DoExpr (ERecordCreate "NameScope" ((fa "scBound" (EVar "bound")) (fa "scImporters" (EVar "importers")) (fa "scCollisions" (EBinOp "++" (EApp (EVar "ownCollisionsOf") (EVar "walk")) (EApp (EApp (EVar "importClashes") (EVar "bound")) (EVar "binds")))) (fa "scPrelude" (EFieldAccess (EVar "prelude") "pnBindings")) (fa "scAliases" (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertAlias")) (EVar "omEmpty")) (EVar "surfaces"))))))))
(DTypeSig true "ownCollisions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisions" ((PVar "prog")) (EApp (EVar "ownCollisionsOf") (EApp (EVar "ownWalkOf") (EVar "prog"))))
(DTypeSig true "bareBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "bareBinding" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scPrelude")))))
(DTypeSig true "qualifiedBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "qualifiedBinding" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "qualifiedBrought") (EVar "scope")) (EVar "q")) (arm (PList) () (EVar "None")) (arm (PVar "ts") () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EVar "RungQualified")) (EVar "ts"))))))
(DTypeSig true "occurrenceBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "occurrenceBinding" ((PVar "scope") (PVar "spelling")) (EMatch (EApp (EApp (EVar "bareBinding") (EVar "scope")) (EVar "spelling")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedBinding") (EVar "scope")) (EVar "spelling")))))
(DTypeSig true "scopeCollisions" (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "scopeCollisions" ((PVar "scope")) (EFieldAccess (EVar "scope") "scCollisions"))
(DTypeSig true "bindingImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bindingImporters" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scImporters")))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedImporters") (EVar "scope")) (EVar "n")))))
(DTypeSig false "qualifiedImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "qualifiedImporters" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "asModule"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "s") "asDecls")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))))) (arm PWild () (EListLit))))
(DTypeSig false "ownBindings" (TyFun (TyCon "String") (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NameBinding"))))))
(DFunDef false "ownBindings" ((PVar "key") (PVar "walk")) (EBlock (DoLet false false (PVar "clashed") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "ocName")) (EVar "c")) (EVar "m")))) (EVar "omEmpty")) (EFieldAccess (EVar "walk") "owClashes"))) (DoLet false true (PVar "bindingOf") (ELam ((PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "bdName")) (EVar "clashed")) (arm (PCon "Some" (PVar "c")) () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Ambiguous") (EVar "RungOwn")) (EListLit (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocFirst")) (EFieldAccess (EVar "b") "bdName")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocSecond")) (EFieldAccess (EVar "b") "bdName")))))) (arm (PCon "None") () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Bound") (EVar "RungOwn")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "b") "bdNs")) (EFieldAccess (EVar "b") "bdName")))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "bindingOf")) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owOrder"))))))
(DTypeSig false "ownIdent" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyCon "Ident")))))
(DFunDef false "ownIdent" ((PVar "key") (PVar "ns") (PVar "n")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "name_scope: the module key is empty"))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "key"))) (EVar "n"))))
(DTypeSig false "ownCollisionsOf" (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisionsOf" ((PVar "walk")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ERecordCreate "NameCollision" ((fa "ncName" (EFieldAccess (EVar "c") "ocName")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungOwn"))) (fa "ncLoc" (EFieldAccess (EVar "c") "ocLoc")))))) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owClashes"))))
(DData Private "OwnWalk" () ((variant "OwnWalk" (ConNamed (field "owFirst" (TyApp (TyCon "OrdMap") (TyCon "Binder"))) (field "owOrder" (TyApp (TyCon "List") (TyCon "Binder"))) (field "owClashes" (TyApp (TyCon "List") (TyCon "OwnClash")))))) ())
(DData Private "OwnClash" () ((variant "OwnClash" (ConNamed (field "ocName" (TyCon "String")) (field "ocFirst" (TyCon "Ns")) (field "ocSecond" (TyCon "Ns")) (field "ocLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Private "Binder" () ((variant "Binder" (ConNamed (field "bdName" (TyCon "String")) (field "bdNs" (TyCon "Ns")) (field "bdLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "ownWalkOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "OwnWalk")))
(DFunDef false "ownWalkOf" ((PVar "prog")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "ownStep")) (EVar "emptyOwnWalk")) (EApp (EApp (EDictApp "flatMap") (EVar "declBinders")) (EVar "prog"))))
(DTypeSig false "emptyOwnWalk" (TyCon "OwnWalk"))
(DFunDef false "emptyOwnWalk" () (ERecordCreate "OwnWalk" ((fa "owFirst" (EVar "omEmpty")) (fa "owOrder" (EListLit)) (fa "owClashes" (EListLit)))))
(DTypeSig false "ownStep" (TyFun (TyCon "OwnWalk") (TyFun (TyCon "Binder") (TyCon "OwnWalk"))))
(DFunDef false "ownStep" ((PVar "walk") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EVar "b") "bdName")) (DoLet false false (PVar "l") (EFieldAccess (EVar "b") "bdLoc")) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "walk") "owFirst")) (arm (PCon "None") () (ERecordUpdate (EVar "walk") ((fa "owFirst" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "b")) (EFieldAccess (EVar "walk") "owFirst"))) (fa "owOrder" (EBinOp "::" (EVar "b") (EFieldAccess (EVar "walk") "owOrder")))))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "prior") "bdNs") (EFieldAccess (EVar "b") "bdNs")) (EApp (EVar "not") (EApp (EApp (EVar "anyClash") (EVar "n")) (EFieldAccess (EVar "walk") "owClashes")))) (EBlock (DoLet false false (PVar "clash") (ERecordCreate "OwnClash" ((fa "ocName" (EVar "n")) (fa "ocFirst" (EFieldAccess (EVar "prior") "bdNs")) (fa "ocSecond" (EFieldAccess (EVar "b") "bdNs")) (fa "ocLoc" (EApp (EApp (EMethodRef "orElse") (EVar "l")) (EFieldAccess (EVar "prior") "bdLoc")))))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "owClashes" (EBinOp "::" (EVar "clash") (EFieldAccess (EVar "walk") "owClashes"))))))) (EVar "walk")))))))
(DTypeSig false "anyClash" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OwnClash")) (TyCon "Bool"))))
(DFunDef false "anyClash" ((PVar "n") (PVar "clashes")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBinOp "==" (EFieldAccess (EVar "c") "ocName") (EVar "n")))) (EVar "clashes")))
(DTypeSig false "declBinders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "declBinders" ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "loc") PWild)) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DTypeSig" PWild (PVar "n") PWild (PVar "loc"))) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DExtern" (PVar "ed"))) (EListLit (EApp (EApp (EVar "ownValue") (EFieldAccess (EVar "ed") "edName")) (EApp (EVar "Some") (EFieldAccess (EVar "ed") "edLoc")))))
(DFunDef false "declBinders" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "letBinder")) (EVar "binds")))
(DFunDef false "declBinders" ((PRec "DInterface" ((rf "methods" None) (rf "ifaceNameLoc" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EVar "methodBinder") (EVar "ifaceNameLoc"))) (EVar "methods")))
(DFunDef false "declBinders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinders") (EVar "d")))
(DFunDef false "declBinders" (PWild) (EListLit))
(DTypeSig false "ownValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Binder"))))
(DFunDef false "ownValue" ((PVar "n") (PVar "l")) (ERecordCreate "Binder" ((fa "bdName" (EVar "n")) (fa "bdNs" (EVar "NsValue")) (fa "bdLoc" (EVar "l")))))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyCon "Binder")))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc"))))
(DTypeSig false "methodBinder" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceMethod") (TyCon "Binder"))))
(DFunDef false "methodBinder" ((PVar "nameLoc") (PCon "IfaceMethod" (PVar "m") PWild PWild (PVar "loc"))) (ERecordCreate "Binder" ((fa "bdName" (EVar "m")) (fa "bdNs" (EVar "NsMethod")) (fa "bdLoc" (EApp (EApp (EVar "orElseOpt") (EVar "loc")) (EVar "nameLoc"))))))
(DTypeSig false "surfaceBinds" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "List") (TyCon "ImportBind"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EVar "surfaceBinds") (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild) PWild)) (EListLit))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "useLoc")) (PVar "exp"))) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "valueDeclsByName") (EVar "exp"))) (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false true (PVar "bindAt") (ELam ((PVar "rung")) (ELam ((PVar "local")) (ELam ((PVar "origin")) (ELam ((PVar "loc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "origin")) (EVar "decls")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "classify")) (EVar "ds")) (arm (PList) () (EListLit)) (arm (PVar "ts") () (EListLit (ERecordCreate "ImportBind" ((fa "ibName" (EVar "local")) (fa "ibRung" (EVar "rung")) (fa "ibTargets" (EVar "ts")) (fa "ibLoc" (EVar "loc")) (fa "ibModule" (EVar "mid")))))))) (arm (PCon "None") () (EListLit)))))))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseGroup" PWild (PVar "members")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "bindAt") (EVar "RungExplicit")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EVar "useMemberOrigin") (EVar "m"))) (EApp (EVar "useMemberLoc") (EVar "m"))))) (EVar "members"))) (arm (PCon "UseName" (PVar "ns")) () (EMatch (ETuple (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "last") (EVar "ns"))) (arm (PTuple (PCon "True") (PCon "Some" (PVar "n"))) () (EApp (EApp (EApp (EApp (EVar "bindAt") (EVar "RungExplicit")) (EVar "n")) (EVar "n")) (EVar "useLoc"))) (arm PWild () (EListLit)))) (arm (PCon "UseWild" PWild) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "bindAt") (EVar "RungWild")) (EVar "v")) (EVar "v")) (EVar "useLoc")))) (EApp (EVar "dedup") (EFieldAccess (EVar "exp") "expValues")))) (arm (PCon "UseAlias" PWild PWild) () (EListLit))))))
(DFunDef false "surfaceBinds" (PWild) (EListLit))
(DTypeSig false "classify" (TyFun (TyCon "ValueDecl") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "classify" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "vdNs") (arm (PCon "NsMethod") () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName"))) (arm PWild () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName")))))
(DTypeSig false "rungTargets" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "RungRow")))))
(DFunDef false "rungTargets" ((PVar "rung") (PVar "binds")) (EBlock (DoLet false false (PTuple (PVar "m") (PVar "order")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "ibRung") (EVar "rung")) (EApp (EApp (EVar "addBind") (EVar "acc")) (EVar "b")) (EVar "acc")))) (ETuple (EVar "omEmpty") (EListLit))) (EVar "binds"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "RungRow") (EVar "n")) (EApp (EApp (EVar "targetsOf") (EVar "n")) (EVar "m"))))) (EApp (EVar "reverseL") (EVar "order"))))))
(DTypeSig false "addBind" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ImportBind") (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "addBind" ((PTuple (PVar "m") (PVar "order")) (PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "m")) (arm (PCon "Some" (PVar "known")) () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EVar "order"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EListLit)) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EBinOp "::" (EFieldAccess (EVar "b") "ibName") (EVar "order"))))))
(DTypeSig false "bringNew" (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "Brought"))))))
(DFunDef false "bringNew" ((PVar "known") (PVar "mid") (PVar "ts")) (EBinOp "++" (EVar "known") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ERecordCreate "Brought" ((fa "brTarget" (EVar "t")) (fa "brModule" (EVar "mid")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "brTarget") (EVar "t")))) (EVar "known"))))) (EVar "ts")))))
(DTypeSig false "targetsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "targetsOf" ((PVar "n") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m"))))
(DTypeSig false "insertRung" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameBinding")) (TyFun (TyCon "RungRow") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))))
(DFunDef false "insertRung" ((PVar "rung") (PVar "m") (PCon "RungRow" (PVar "n") (PVar "ts"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "rungBinding") (EVar "rung")) (EVar "ts"))) (EVar "m")))
(DTypeSig false "insertImporters" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "RungRow") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "insertImporters" ((PVar "m") (PCon "RungRow" (PVar "n") (PVar "ts"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brModule"))) (EVar "ts"))) (EVar "m")))
(DTypeSig false "rungBinding" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyCon "NameBinding"))))
(DFunDef false "rungBinding" ((PVar "rung") (PList (PVar "b"))) (EApp (EApp (EVar "Bound") (EVar "rung")) (EFieldAccess (EVar "b") "brTarget")))
(DFunDef false "rungBinding" ((PVar "rung") (PVar "ts")) (EApp (EApp (EVar "Ambiguous") (EVar "rung")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brTarget"))) (EVar "ts"))))
(DTypeSig false "importClashes" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameBinding")) (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "NameCollision")))))
(DFunDef false "importClashes" ((PVar "bound") (PVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EMatch (ETuple (EFieldAccess (EVar "b") "ibRung") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "bound")) (EFieldAccess (EVar "b") "ibTargets")) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") (PCons PWild PWild))) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm PWild () (EListLit))))) (EVar "binds")))
(DTypeSig false "ownClash" (TyFun (TyCon "ImportBind") (TyCon "NameCollision")))
(DFunDef false "ownClash" ((PVar "b")) (ERecordCreate "NameCollision" ((fa "ncName" (EFieldAccess (EVar "b") "ibName")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungExplicit"))) (fa "ncLoc" (EApp (EVar "Some") (EFieldAccess (EVar "b") "ibLoc"))))))
(DTypeSig false "insertAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))) (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EApp (EVar "insertAlias") (EVar "m")) (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DUse" PWild (PAs "path" (PCon "UseAlias" PWild (PVar "a"))) PWild) (PVar "exp"))) (EBlock (DoLet false false (PVar "surface") (ERecordCreate "AliasSurface" ((fa "asModule" (EApp (EVar "useModId") (EVar "path"))) (fa "asDecls" (EApp (EVar "valueDeclsByName") (EVar "exp")))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "a")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EVar "m"))) (EListLit (EVar "surface")))) (EVar "m")))))
(DFunDef false "insertAlias" ((PVar "m") PWild) (EVar "m"))
(DTypeSig false "qualifiedBrought" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "qualifiedBrought" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "known") (PVar "s")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "s") "asModule")) (EApp (EApp (EMethodRef "filterMap") (EVar "classify")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "s") "asDecls"))))))) (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))) (arm PWild () (EListLit))))
(DTypeSig false "preludeBindings" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))
(DFunDef false "preludeBindings" ((PVar "prelude")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "d"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "m")) (EVar "m") (EMatch (EApp (EVar "classify") (EVar "d")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EVar "i"))) (EVar "m"))) (arm (PCon "None") () (EVar "m")))))) (EVar "omEmpty")) (EFieldAccess (EVar "prelude") "expValueOrigins")))
