# META
source_lines=687
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_scope.mdk — the per-file scope model of the lint rules: every
-- binder of one file with its kind and span, and for every identifier use the
-- binder it resolves to.  Built from the raw (pre-desugar) AST with a scope
-- it carries down, the walk `tools/refindex_walk.mdk` runs for references, but without its
-- project-wide index tables: one file in, one immutable value out.
--
-- A use resolves to the innermost level that binds its name; a file's own
-- top-level names shadow its imports.  A name no level binds is unresolved,
-- which is what an `import m.*` member looks like (`wildImports` lists those
-- modules).  The walk is built on `frontend.ast_walk`: the binding forms are
-- named here and every other node descends through `childExprs`, so a new
-- expression constructor that binds a name is the one case this walk must learn.

import frontend.ast.{
  guardMissName,
  Arm(..),
  Constraint(..),
  EffAtomTy(..),
  Field(..),
  Require(..),
  Section(..),
  Super(..),
  Ty(..),
  Variant(..),
  ConPayload(..),
  deriveRefName,
  Decl(..),
  DoStmt(..),
  Expr(..),
  ExternDecl(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  IfaceMethod(..),
  LetBind(..),
  Loc(..),
  Pat(..),
  PropParam(..),
  RecPatField(..),
  UseMember(..),
  UsePath(..),
  bareDecl,
  noDeclLoc,
  qualTermLabels,
}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import array.{make as arrayMake, get as arrayGet, setInPlace as arraySet}
import hash_map.{HashMap, new, insertInPlace, get, values}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omInsert, omLookup}
import support.util.{longerThan, reverseL, startsWith}

-- Where a name is bound.  `BImport` is a member of an `import m.{…}` group,
-- `BTopLevel` a file-level function, extern or interface method, `BLetGroup` a
-- file-level `let rec … with …` binding, `BWhere` a `where` or local
-- `let rec` binding, `BLet` a `let` pattern, `BLambda` a lambda parameter,
-- `BParam` a function, method or `prop` parameter, `BMatchArm` a `match` arm or
-- guard-bind pattern and `BDoBind` a `do` statement's bind pattern.
public export data BinderKind =
  | BParam
  | BLet
  | BLambda
  | BMatchArm
  | BDoBind
  | BWhere
  | BLetGroup
  | BImport
  | BTopLevel
  deriving (Eq, Debug)

-- One bound name.  `binderSpan` is the name token where the parser kept one.
-- `binderFrom` is the module path of an import member and `binderOrigin` the
-- name it has in that module (they differ under `a as b`); both are empty for
-- every other kind.  `binderId` is unique within one file.
public export data Binder = Binder {
  binderName : String,
  binderKind : BinderKind,
  binderSpan : Loc,
  binderId : Int,
  binderFrom : List String,
  binderOrigin : String,
}

-- One identifier use: the name, the span of its nearest enclosing node with
-- one, and the binder it resolved to (`None` = unresolved).
public export data Use = Use {
  useName : String,
  useSite : Loc,
  useBinder : Option Binder,
}

-- Abstract: read through the accessors below.  `fsSites` maps the start
-- position of every binder site, every alternate or-pattern and clause site, and
-- every resolved use to its binder; `fsCounts` is the use count per binder id.
export data FileScopes = FileScopes {
  fsBinders : List Binder,
  fsUses : List Use,
  fsWild : List (List String),
  fsSites : HashMap Int Binder,
  fsCounts : Array Int,
}

-- Walk state: binders and uses newest first, alternate sites, the id counter,
-- and the binders named where no expression variable stands (see `declNames`).
data W =
  W (Ref (List Binder)) (Ref (List Use)) (Ref (List (Loc, Binder))) (Ref Int) (Ref (List Binder))

-- What a position sees, innermost first: the binders of the nearest local levels,
-- [scRecent], a level a list, those of every level around them by name, [scOuter],
-- the file's own names and its import members.  At most `recentLevels` levels of at
-- most `shortLevel` binders are held as lists, so a lookup scans a bounded number of
-- binders however deep or wide the scope is.
data Scope = Scope {
  scRecent : List (List Binder),
  scOuter : OrdMap Binder,
  scTops : HashMap String Binder,
  scImports : HashMap String Binder,
}

-- (name, name token, kind, import module path, import origin name)
data Site = Site String Loc BinderKind (List String) String

-- A position as one Int: no per-site string.  Distinct for every column below
-- 2^32 and line below 2^30, which holds a 4 GiB line and stays inside `Int`'s
-- 63 bits; a source string larger than that cannot be held.
siteKey : Loc -> Int
siteKey (Loc _ l c _ _) = l * 4294967296 + c

-- The binder a position stands for: a use resolves to what it names, a binder
-- site (or an alternate site of the same binder) to itself.
export
binderOf : FileScopes -> Loc -> Option Binder
binderOf fs loc = get (siteKey loc) fs.fsSites

-- The modules a file imports with `import m.*`.
export
wildImports : FileScopes -> List (List String)
wildImports fs = fs.fsWild

-- Every use of `name`, resolved or not, whose position lies on a line in
-- `[fromLine, toLine]`.
export
usesNamedIn : FileScopes -> Int -> Int -> String -> List Use
usesNamedIn fs fromLine toLine name =
  filter
    (u => u.useName == name && lineWithin fromLine toLine u.useSite)
    fs.fsUses

-- Every binder of `name` that sits on a line in `[fromLine, toLine]`.
export
bindersNamedIn : FileScopes -> Int -> Int -> String -> List Binder
bindersNamedIn fs fromLine toLine name =
  filter
    (b => b.binderName == name && lineWithin fromLine toLine b.binderSpan)
    fs.fsBinders

-- Every name the file binds or uses.
export
namesOf : FileScopes -> OrdMap Unit
namesOf fs =
  omFromNames
    (map (b => b.binderName) fs.fsBinders ++ map (u => u.useName) fs.fsUses)
    omEmpty

-- Every binder of `name` in the file.
export
bindersNamed : FileScopes -> String -> List Binder
bindersNamed fs name = filter (b => b.binderName == name) fs.fsBinders

lineWithin : Int -> Int -> Loc -> Bool
lineWithin lo hi (Loc _ l _ _ _) = lo <= l && l <= hi

-- Whether a binder is one of an expression's or a clause's own, not of the file.
export
isLocalBinder : Binder -> Bool
isLocalBinder binder = localKind binder.binderKind

-- The local binders of the file.
export
localBinders : FileScopes -> List Binder
localBinders fs = filter isLocalBinder fs.fsBinders

localKind : BinderKind -> Bool
localKind BImport = False
localKind BTopLevel = False
localKind BLetGroup = False
localKind BParam = True
localKind BLet = True
localKind BLambda = True
localKind BMatchArm = True
localKind BDoBind = True
localKind BWhere = True

-- How many uses resolved to the binder.
useCount : FileScopes -> Binder -> Int
useCount fs b = optionOr 0 (arrayGet b.binderId fs.fsCounts)

-- The local binders nothing uses, in source order.  A name starting with `_` is
-- an intentional discard and is not reported; file-level names and import
-- members are not either, since another module may use them (see `importUses`).
export
unusedBinders : FileScopes -> List Binder
unusedBinders fs =
  filter
    (b => isLocalBinder b && not (isDiscard b.binderName) && useCount fs b == 0)
    fs.fsBinders

isDiscard : String -> Bool
isDiscard name = startsWith "_" name

-- Every import member with the number of uses that resolved to it.
export
importUses : FileScopes -> List (Binder, Int)
importUses fs =
  map
    (b => (b, useCount fs b))
    (filter (b => b.binderKind == BImport) fs.fsBinders)

-- A name the walk meets where no expression variable stands counts as a use of
-- the binder it resolves to, without becoming a `Use` (the position tables and
-- `FileScopes`' list of uses keep describing expression variables only).
noteMentions : W -> Scope -> List String -> Unit
noteMentions w scope names = each (noteMention w scope) names

noteMention : W -> Scope -> String -> Unit
noteMention (W _ _ _ _ ms) scope n = match lookupScope n scope
  Some b => ms := b :: !ms
  None => ()

-- The names a declaration writes outside its bodies: types, constraints,
-- interface and `deriving` names.
declNames : Decl -> List String
declNames (DTypeSig _ _ ty _) = tyNames ty
declNames (DExtern (ExternDecl { edTy = ty, ... })) = tyNames ty
declNames (DData { dataCtors, dataDerives, ... }) =
  flatMap variantNames dataCtors ++ map deriveRefName dataDerives
declNames (DNewtype { newtypeFieldTy, newtypeDerives, ... }) =
  tyNames newtypeFieldTy ++ map deriveRefName newtypeDerives
declNames (DTypeAlias { tyAliasRhs, ... }) = tyNames tyAliasRhs
declNames (DInterface { supers, methods, ... }) =
  map superName supers ++ flatMap ifaceMethodNames methods
declNames (DImpl { iface, tys, reqs, ... }) =
  iface :: flatMap tyNames tys ++ flatMap requireNames reqs
declNames _ = []

variantNames : Variant -> List String
variantNames (Variant _ (ConPos tys)) = flatMap tyNames tys
variantNames (Variant _ (ConNamed fields _)) = flatMap fieldNames fields

fieldNames : Field -> List String
fieldNames (Field _ ty) = tyNames ty

superName : Super -> String
superName (Super { superHead, ... }) = superHead

ifaceMethodNames : IfaceMethod -> List String
ifaceMethodNames (IfaceMethod _ ty _ _) = tyNames ty

requireNames : Require -> List String
requireNames (Require { requireHead, requireArgs, ... }) =
  requireHead :: flatMap tyNames requireArgs

constraintNames : Constraint -> List String
constraintNames (Constraint { constraintHead, constraintArgs, ... }) =
  constraintHead :: flatMap tyNames constraintArgs

tyNames : Ty -> List String
tyNames (TyCon { tyConName = n, ... }) = [n]
tyNames (TyVar _) = []
tyNames (TyApp f x) = tyNames f ++ tyNames x
tyNames (TyFun a b) = tyNames a ++ tyNames b
tyNames (TyTuple ts) = flatMap tyNames ts
tyNames (TyEffect es _ t) = map effLabel es ++ tyNames t
tyNames (TyConstrained cs t) = flatMap constraintNames cs ++ tyNames t
tyNames (TyNamed _ t eff) = map effLabel (toList eff) ++ tyNames t
tyNames (TyQual t terms _) = qualTermLabels terms ++ tyNames t
tyNames (TyRow es _ _) = map effLabel es
tyNames (TyAuth _ _) = []

effLabel : EffAtomTy -> String
effLabel a = a.eatLabel

ownerNames : BodyOwner -> List String
ownerNames (OwnerClause _ ps) = flatMap patNames ps
ownerNames (OwnerImplMethod _ _ ps) = flatMap patNames ps
ownerNames (OwnerIfaceDefault _ _ ps) = flatMap patNames ps
ownerNames (OwnerTest _) = []
ownerNames (OwnerProp _ params) = flatMap propParamNames params
ownerNames (OwnerLetGroup _ ps) = flatMap patNames ps

propParamNames : PropParam -> List String
propParamNames (PropParam _ _ _ ty) = tyNames ty

-- The names an expression node writes itself: annotations, record and
-- collection literals, operators.  Its patterns are `patNames`' business.
leafNames : Expr -> List String
leafNames (EAnnot _ ty) = tyNames ty
leafNames (EHeadAnnot _ ty) = tyNames ty
leafNames (ERecordCreate n _ _) = [n]
leafNames (EVariantUpdate n _ _ _) = [n]
leafNames (EMapLit n _) = [n]
leafNames (ESetLit n _) = [n]
leafNames (EBinOp op _ _ _) = [op]
leafNames (EUnOp op _ _) = [op]
leafNames (EInfix op _ _) = [op]
leafNames (ESection s) = sectionNames s
leafNames _ = []

sectionNames : Section -> List String
sectionNames (SecBare op _) = [op]
sectionNames (SecRight op _ _) = [op]
sectionNames (SecLeft _ op _) = [op]

patNames : Pat -> List String
patNames (PCon n _ ps) = n :: flatMap patNames ps
patNames (PCons a b) = patNames a ++ patNames b
patNames (PTuple ps) = flatMap patNames ps
patNames (PList ps) = flatMap patNames ps
patNames (PAs _ _ _ p | PLoc _ p) = patNames p
patNames (POr ps) = flatMap patNames ps
patNames (PRec n _ fields _) = n :: flatMap recFieldNames fields
patNames (PAnn p ty) = patNames p ++ tyNames ty
patNames (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = []

recFieldNames : RecPatField -> List String
recFieldNames (RecPatField _ _ _ (Some p)) = patNames p
recFieldNames _ = []

-- ── building ──────────────────────────────────────────────────────────────────
export
buildScopes : List Decl -> FileScopes
buildScopes decls =
  let prog = map bareDecl decls
  let w = W (Ref []) (Ref []) (Ref []) (Ref 0) (Ref [])
  let imports = mintTable w (flatMap importSites prog)
  let tops = mintTable w (flatMap topSites prog)
  let scope = Scope {
    scRecent = [],
    scOuter = omEmpty,
    scTops = tops,
    scImports = imports,
  }
  walkDecls w scope prog
  finish w (flatMap wildPaths prog)

finish : W -> List (List String) -> FileScopes
finish (W bs us alts _ ms) wild =
  let binders = reverseL !bs
  let uses = reverseL !us
  let sites = new ()
  let counts = arrayMake (length binders) 0
  each (setUseSite sites) uses
  each (setBinderSite sites) binders
  each (setAltSite sites) (reverseL !alts)
  each (countUse counts) uses
  each (countBinder counts) !ms
  FileScopes {
    fsBinders = binders,
    fsUses = uses,
    fsWild = wild,
    fsSites = sites,
    fsCounts = counts,
  }

setUseSite : HashMap Int Binder -> Use -> Unit
setUseSite m (Use { useSite = loc, useBinder = (Some b), ... }) =
  insertInPlace (siteKey loc) b m
setUseSite _ _ = ()

setBinderSite : HashMap Int Binder -> Binder -> Unit
setBinderSite m b = insertInPlace (siteKey b.binderSpan) b m

setAltSite : HashMap Int Binder -> (Loc, Binder) -> Unit
setAltSite m (loc, b) = insertInPlace (siteKey loc) b m

countBinder : Array Int -> Binder -> Unit
countBinder m b = bump m b.binderId

countUse : Array Int -> Use -> Unit
countUse m (Use { useBinder = (Some b), ... }) = bump m b.binderId
countUse _ _ = ()

bump : Array Int -> Int -> Unit
bump m i = arraySet i (optionOr 0 (arrayGet i m) + 1) m

-- ── binder sites ──────────────────────────────────────────────────────────────
importSites : Decl -> List Site
importSites (DUse _ (UseGroup path members) _) = map (importSite path) members
importSites _ = []

importSite : List String -> UseMember -> Site
importSite path (UseMember n _ loc alias) =
  Site (optionOr n alias) loc BImport path n

wildPaths : Decl -> List (List String)
wildPaths (DUse _ (UseWild path) _) = [path]
wildPaths _ = []

topSites : Decl -> List Site
topSites (DFunDef _ n _ _ site _) = [plainSite n site BTopLevel]
topSites (DExtern (ExternDecl { edName = n, edLoc = l, ... })) =
  [plainSite n l BTopLevel]
topSites (DLetGroup _ binds) = map (letBindSite BLetGroup) binds
topSites (DInterface { methods, ... }) = flatMap ifaceMethodSite methods
topSites _ = []

ifaceMethodSite : IfaceMethod -> List Site
ifaceMethodSite (IfaceMethod n _ _ loc) =
  [plainSite n (optionOr noDeclLoc loc) BTopLevel]

plainSite : String -> Loc -> BinderKind -> Site
plainSite n loc k = Site n loc k [] ""

letBindSite : BinderKind -> LetBind -> Site
letBindSite k (LetBind n _ loc _) = plainSite n loc k

-- How a binder name token is written: plainly, as a record pun (a field `{x}`
-- that binds `x`, so renaming the binder renames the field), or as the binder of
-- an as-pattern `x@p`.
public export data SiteKind = SitePlain | SitePun | SiteAs deriving (Eq)

-- One binder name token: its name, its span and how it is written.
public export data NameSite = NameSite String Loc SiteKind

-- The names a pattern binds, with their name tokens.  Every alternative of an
-- or-pattern is listed: the later ones become alternate sites of the first's
-- binder (`enter` joins equal names).
export
patNameSites : Pat -> List NameSite
patNameSites (PVar x l _) =
  if x == guardMissName then [] else [NameSite x l SitePlain]
patNameSites PWild = []
patNameSites (PLit _) = []
patNameSites (PCon _ _ ps) = flatMap patNameSites ps
patNameSites (PCons a b) = patNameSites a ++ patNameSites b
patNameSites (PTuple ps) = flatMap patNameSites ps
patNameSites (PList ps) = flatMap patNameSites ps
patNameSites (PAs x l _ p) = NameSite x l SiteAs :: patNameSites p
patNameSites (POr ps) = flatMap patNameSites ps
patNameSites (PRng _ _ _) = []
patNameSites (PRec _ _ fields _) = flatMap recFieldNameSites fields
patNameSites (PAnn p _ | PLoc _ p) = patNameSites p

recFieldNameSites : RecPatField -> List NameSite
recFieldNameSites (RecPatField name l _ None) = [NameSite name l SitePun]
recFieldNameSites (RecPatField _ _ _ (Some p)) = patNameSites p

-- The parameter name tokens a body owner writes.
export
ownerNameSites : BodyOwner -> List NameSite
ownerNameSites (OwnerClause _ ps) = flatMap patNameSites ps
ownerNameSites (OwnerImplMethod _ _ ps) = flatMap patNameSites ps
ownerNameSites (OwnerIfaceDefault _ _ ps) = flatMap patNameSites ps
ownerNameSites (OwnerTest _) = []
ownerNameSites (OwnerProp _ params) = map propParamNameSite params
ownerNameSites (OwnerLetGroup _ ps) = flatMap patNameSites ps

propParamNameSite : PropParam -> NameSite
propParamNameSite (PropParam n l _ _) = NameSite n l SitePlain

binderSite : BinderKind -> NameSite -> Site
binderSite k (NameSite n l _) = plainSite n l k

patSites : BinderKind -> Pat -> List Site
patSites k p = map (binderSite k) (patNameSites p)

ownerSites : BodyOwner -> List Site
ownerSites owner = map (binderSite BParam) (ownerNameSites owner)

-- ── scopes ────────────────────────────────────────────────────────────────────
-- The most levels a scope holds as lists.
recentLevels : Int
recentLevels = 8

-- The most binders a level held as a list has.
shortLevel : Int
shortLevel = 8

-- [scope] with the level [sites] bind inside it.  A name met again in the same level
-- is another site of the binder already minted (an or-pattern's later alternative, a
-- later clause of one function), not a new binder.
enter : W -> List Site -> Scope -> Scope
enter _ [] scope = scope
enter w sites scope
  | longerThan shortLevel sites =
    let level = values (mintTable w sites)
    { scope |
      scRecent = [],
      scOuter = indexLevel level (outerWithRecent scope),
    }
  | longerThan (recentLevels - 1) scope.scRecent = { scope |
    scRecent = [mintLevel w [] sites],
    scOuter = outerWithRecent scope,
  }
  | otherwise = { scope | scRecent = mintLevel w [] sites :: scope.scRecent }

-- The outer index with the recent levels in it, an inner binder over an outer one.
outerWithRecent : Scope -> OrdMap Binder
outerWithRecent scope = foldRight indexLevel scope.scOuter scope.scRecent

indexLevel : List Binder -> OrdMap Binder -> OrdMap Binder
indexLevel level outer = fold (m b => omInsert b.binderName b m) outer level

-- The binders of [sites] by name.
mintTable : W -> List Site -> HashMap String Binder
mintTable w sites =
  let index = new ()
  each (mintInto w index) sites
  index

mintInto : W -> HashMap String Binder -> Site -> Unit
mintInto w index (Site n l k from origin) = match get n index
  Some b => pushAlt w l b
  None => insertInPlace n (mintOne w n l k from origin) index

mintLevel : W -> List Binder -> List Site -> List Binder
mintLevel _ acc [] = acc
mintLevel w acc ((Site n l k from origin) :: rest) = match findBinder n acc
  Some b =>
    pushAlt w l b
    mintLevel w acc rest
  None => mintLevel w (mintOne w n l k from origin :: acc) rest

pushAlt : W -> Loc -> Binder -> Unit
pushAlt (W _ _ alts _ _) l b = alts := (l, b) :: !alts

mintOne : W -> String -> Loc -> BinderKind -> List String -> String -> Binder
mintOne (W bs _ _ counter _) n l k from origin =
  let id = !counter
  counter := id + 1
  let b = Binder {
    binderName = n,
    binderKind = k,
    binderSpan = l,
    binderId = id,
    binderFrom = from,
    binderOrigin = origin,
  }
  bs := b :: !bs
  b

findBinder : String -> List Binder -> Option Binder
findBinder n = find (b => b.binderName == n)

lookupScope : String -> Scope -> Option Binder
lookupScope n scope = lookupRecent scope.scRecent
  where
    lookupRecent (level :: rest) = match findBinder n level
      None => lookupRecent rest
      found => found
    lookupRecent [] = match omLookup n scope.scOuter
      None => match get n scope.scTops
        None => get n scope.scImports
        found => found
      found => found

noteUse : W -> Scope -> Loc -> String -> Unit
noteUse (W _ us _ _ _) scope loc n =
  us :=
    Use { useName = n, useSite = loc, useBinder = lookupScope n scope } :: !us

-- ── the walk ──────────────────────────────────────────────────────────────────
walkDecls : W -> Scope -> List Decl -> Unit
walkDecls w scope xs0 = go xs0
  where
    go [] = ()
    go (d :: rest) =
      noteMentions w scope (declNames d)
      walkBodies w scope (declBodies d)
      go rest

walkBodies : W -> Scope -> List DeclBody -> Unit
walkBodies w scope xs0 = go xs0
  where
    go [] = ()
    go ((DeclBody owner body) :: rest) =
      noteMentions w scope (ownerNames owner)
      walkExpr w (enter w (ownerSites owner) scope) noDeclLoc body
      go rest

walkExpr : W -> Scope -> Loc -> Expr -> Unit
walkExpr w scope _ (ELoc l e) = walkExpr w scope l e
walkExpr w scope _ (EDoOrigin l e) = walkExpr w scope l e
walkExpr w scope loc (EVar n) = noteUse w scope loc n
walkExpr w scope loc (ELam ps body) =
  noteMentions w scope (flatMap patNames ps)
  walkExpr w (enter w (flatMap (patSites BLambda) ps) scope) loc body
walkExpr w scope loc (ELet _ isRec p rhs body) =
  noteMentions w scope (patNames p)
  let inner = enter w (patSites BLet p) scope
  walkExpr w (letRhsScope isRec inner scope) loc rhs
  walkExpr w inner loc body
walkExpr w scope loc (ELetGroup binds body) =
  let scope1 = enter w (map (letBindSite BWhere) binds) scope
  walkClauses w scope1 loc (flatMap letBindClauses binds)
  walkExpr w scope1 loc body
walkExpr w scope loc (EMatch scrut arms) =
  walkExpr w scope loc scrut
  walkArms w scope loc arms
walkExpr w scope loc (EBlock stmts) = walkStmts w scope loc stmts
walkExpr w scope loc (EDo _ stmts) = walkStmts w scope loc stmts
walkExpr w scope loc (EGuards arms) = walkGuardArms w scope loc arms
walkExpr w scope loc e =
  noteMentions w scope (leafNames e)
  walkEach w scope loc (childExprs e)

-- The scope a `let` right-hand side sees: its own binders only when recursive.
letRhsScope : Bool -> Scope -> Scope -> Scope
letRhsScope isRec inner scope = if isRec then inner else scope

letBindClauses : LetBind -> List FunClause
letBindClauses (LetBind _ clauses _ _) = clauses

walkEach : W -> Scope -> Loc -> List Expr -> Unit
walkEach w scope loc xs0 = go xs0
  where
    go [] = ()
    go (e :: rest) =
      walkExpr w scope loc e
      go rest

walkClauses : W -> Scope -> Loc -> List FunClause -> Unit
walkClauses w scope loc xs0 = go xs0
  where
    go [] = ()
    go ((FunClause ps body) :: rest) =
      noteMentions w scope (flatMap patNames ps)
      walkExpr w (enter w (flatMap (patSites BParam) ps) scope) loc body
      go rest

walkArms : W -> Scope -> Loc -> List Arm -> Unit
walkArms w scope loc xs0 = go xs0
  where
    go [] = ()
    go ((Arm p gs body) :: rest) =
      noteMentions w scope (patNames p)
      let scope1 = enter w (patSites BMatchArm p) scope
      let scope2 = walkGuards w scope1 loc gs
      walkExpr w scope2 loc body
      go rest

walkGuardArms : W -> Scope -> Loc -> List GuardArm -> Unit
walkGuardArms w scope loc xs0 = go xs0
  where
    go [] = ()
    go ((GuardArm gs body) :: rest) =
      let scope2 = walkGuards w scope loc gs
      walkExpr w scope2 loc body
      go rest

-- A guard list threads scope: a `Pat <- e` guard binds for the guards after it.
walkGuards : W -> Scope -> Loc -> List Guard -> Scope
walkGuards w scope0 loc xs0 = go scope0 xs0
  where
    go scope [] = scope
    go scope ((GBool e) :: rest) =
      walkExpr w scope loc e
      go scope rest
    go scope ((GBind p e) :: rest) =
      noteMentions w scope (patNames p)
      walkExpr w scope loc e
      go (enter w (patSites BMatchArm p) scope) rest

walkStmts : W -> Scope -> Loc -> List DoStmt -> Unit
walkStmts w scope0 loc xs0 = go scope0 xs0
  where
    go _ [] = ()
    go scope ((DoExpr e) :: rest) =
      walkExpr w scope loc e
      go scope rest
    go scope ((DoBind p e) :: rest) =
      noteMentions w scope (patNames p)
      walkExpr w scope loc e
      go (enter w (patSites BDoBind p) scope) rest
    go scope ((DoLet _ isRec p e _) :: rest) =
      noteMentions w scope (patNames p)
      let inner = enter w (patSites BLet p) scope
      walkExpr w (letRhsScope isRec inner scope) loc e
      go inner rest
    go scope ((DoAssign x e) :: rest) =
      walkAssign w scope loc x e
      go scope rest

-- An assignment uses its target and then walks the assigned expression.
walkAssign : W -> Scope -> Loc -> String -> Expr -> Unit
walkAssign w scope loc x e =
  noteUse w scope loc x
  walkExpr w scope loc e
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "Arm" true) (mem "Constraint" true) (mem "EffAtomTy" true) (mem "Field" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "Variant" true) (mem "ConPayload" true) (mem "deriveRefName" false) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true) (mem "UseMember" true) (mem "UsePath" true) (mem "bareDecl" false) (mem "noDeclLoc" false) (mem "qualTermLabels" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("array") ((mem "make" false "arrayMake") (mem "get" false "arrayGet") (mem "setInPlace" false "arraySet"))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "get" false) (mem "values" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "longerThan" false) (mem "reverseL" false) (mem "startsWith" false))))
(DData Public "BinderKind" () ((variant "BParam" (ConPos)) (variant "BLet" (ConPos)) (variant "BLambda" (ConPos)) (variant "BMatchArm" (ConPos)) (variant "BDoBind" (ConPos)) (variant "BWhere" (ConPos)) (variant "BLetGroup" (ConPos)) (variant "BImport" (ConPos)) (variant "BTopLevel" (ConPos))) ())
(DImpl true "Eq" ((TyCon "BinderKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BParam") (PCon "BParam")) () (EVar "True")) (arm (PTuple (PCon "BLet") (PCon "BLet")) () (EVar "True")) (arm (PTuple (PCon "BLambda") (PCon "BLambda")) () (EVar "True")) (arm (PTuple (PCon "BMatchArm") (PCon "BMatchArm")) () (EVar "True")) (arm (PTuple (PCon "BDoBind") (PCon "BDoBind")) () (EVar "True")) (arm (PTuple (PCon "BWhere") (PCon "BWhere")) () (EVar "True")) (arm (PTuple (PCon "BLetGroup") (PCon "BLetGroup")) () (EVar "True")) (arm (PTuple (PCon "BImport") (PCon "BImport")) () (EVar "True")) (arm (PTuple (PCon "BTopLevel") (PCon "BTopLevel")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "BinderKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "BParam") () (ELit (LString "BParam"))) (arm (PCon "BLet") () (ELit (LString "BLet"))) (arm (PCon "BLambda") () (ELit (LString "BLambda"))) (arm (PCon "BMatchArm") () (ELit (LString "BMatchArm"))) (arm (PCon "BDoBind") () (ELit (LString "BDoBind"))) (arm (PCon "BWhere") () (ELit (LString "BWhere"))) (arm (PCon "BLetGroup") () (ELit (LString "BLetGroup"))) (arm (PCon "BImport") () (ELit (LString "BImport"))) (arm (PCon "BTopLevel") () (ELit (LString "BTopLevel")))))))
(DData Public "Binder" () ((variant "Binder" (ConNamed (field "binderName" (TyCon "String")) (field "binderKind" (TyCon "BinderKind")) (field "binderSpan" (TyCon "Loc")) (field "binderId" (TyCon "Int")) (field "binderFrom" (TyApp (TyCon "List") (TyCon "String"))) (field "binderOrigin" (TyCon "String"))))) ())
(DData Public "Use" () ((variant "Use" (ConNamed (field "useName" (TyCon "String")) (field "useSite" (TyCon "Loc")) (field "useBinder" (TyApp (TyCon "Option") (TyCon "Binder")))))) ())
(DData Abstract "FileScopes" () ((variant "FileScopes" (ConNamed (field "fsBinders" (TyApp (TyCon "List") (TyCon "Binder"))) (field "fsUses" (TyApp (TyCon "List") (TyCon "Use"))) (field "fsWild" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (field "fsSites" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder"))) (field "fsCounts" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DData Private "W" () ((variant "W" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Binder"))) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Use"))) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Binder")))) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Binder")))))) ())
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scRecent" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Binder")))) (field "scOuter" (TyApp (TyCon "OrdMap") (TyCon "Binder"))) (field "scTops" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder"))) (field "scImports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder")))))) ())
(DData Private "Site" () ((variant "Site" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderKind") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) ())
(DTypeSig false "siteKey" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "siteKey" ((PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild)) (EBinOp "+" (EBinOp "*" (EVar "l") (ELit (LInt 4294967296))) (EVar "c")))
(DTypeSig true "binderOf" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "binderOf" ((PVar "fs") (PVar "loc")) (EApp (EApp (EVar "get") (EApp (EVar "siteKey") (EVar "loc"))) (EFieldAccess (EVar "fs") "fsSites")))
(DTypeSig true "wildImports" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildImports" ((PVar "fs")) (EFieldAccess (EVar "fs") "fsWild"))
(DTypeSig true "usesNamedIn" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Use")))))))
(DFunDef false "usesNamedIn" ((PVar "fs") (PVar "fromLine") (PVar "toLine") (PVar "name")) (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "u") "useName") (EVar "name")) (EApp (EApp (EApp (EVar "lineWithin") (EVar "fromLine")) (EVar "toLine")) (EFieldAccess (EVar "u") "useSite"))))) (EFieldAccess (EVar "fs") "fsUses")))
(DTypeSig true "bindersNamedIn" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Binder")))))))
(DFunDef false "bindersNamedIn" ((PVar "fs") (PVar "fromLine") (PVar "toLine") (PVar "name")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderName") (EVar "name")) (EApp (EApp (EApp (EVar "lineWithin") (EVar "fromLine")) (EVar "toLine")) (EFieldAccess (EVar "b") "binderSpan"))))) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig true "namesOf" (TyFun (TyCon "FileScopes") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "namesOf" ((PVar "fs")) (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "binderName"))) (EFieldAccess (EVar "fs") "fsBinders")) (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "useName"))) (EFieldAccess (EVar "fs") "fsUses")))) (EVar "omEmpty")))
(DTypeSig true "bindersNamed" (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Binder")))))
(DFunDef false "bindersNamed" ((PVar "fs") (PVar "name")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderName") (EVar "name")))) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig false "lineWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyCon "Bool")))))
(DFunDef false "lineWithin" ((PVar "lo") (PVar "hi") (PCon "Loc" PWild (PVar "l") PWild PWild PWild)) (EBinOp "&&" (EBinOp "<=" (EVar "lo") (EVar "l")) (EBinOp "<=" (EVar "l") (EVar "hi"))))
(DTypeSig true "isLocalBinder" (TyFun (TyCon "Binder") (TyCon "Bool")))
(DFunDef false "isLocalBinder" ((PVar "binder")) (EApp (EVar "localKind") (EFieldAccess (EVar "binder") "binderKind")))
(DTypeSig true "localBinders" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "localBinders" ((PVar "fs")) (EApp (EApp (EVar "filter") (EVar "isLocalBinder")) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig false "localKind" (TyFun (TyCon "BinderKind") (TyCon "Bool")))
(DFunDef false "localKind" ((PCon "BImport")) (EVar "False"))
(DFunDef false "localKind" ((PCon "BTopLevel")) (EVar "False"))
(DFunDef false "localKind" ((PCon "BLetGroup")) (EVar "False"))
(DFunDef false "localKind" ((PCon "BParam")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BLet")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BLambda")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BMatchArm")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BDoBind")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BWhere")) (EVar "True"))
(DTypeSig false "useCount" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Binder") (TyCon "Int"))))
(DFunDef false "useCount" ((PVar "fs") (PVar "b")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "arrayGet") (EFieldAccess (EVar "b") "binderId")) (EFieldAccess (EVar "fs") "fsCounts"))))
(DTypeSig true "unusedBinders" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "unusedBinders" ((PVar "fs")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "b")) (EApp (EVar "not") (EApp (EVar "isDiscard") (EFieldAccess (EVar "b") "binderName")))) (EBinOp "==" (EApp (EApp (EVar "useCount") (EVar "fs")) (EVar "b")) (ELit (LInt 0)))))) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig false "isDiscard" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDiscard" ((PVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "_"))) (EVar "name")))
(DTypeSig true "importUses" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyTuple (TyCon "Binder") (TyCon "Int")))))
(DFunDef false "importUses" ((PVar "fs")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EApp (EVar "useCount") (EVar "fs")) (EVar "b"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")))) (EFieldAccess (EVar "fs") "fsBinders"))))
(DTypeSig false "noteMentions" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "noteMentions" ((PVar "w") (PVar "scope") (PVar "names")) (EApp (EApp (EVar "each") (EApp (EApp (EVar "noteMention") (EVar "w")) (EVar "scope"))) (EVar "names")))
(DTypeSig false "noteMention" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteMention" ((PCon "W" PWild PWild PWild PWild (PVar "ms")) (PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupScope") (EVar "n")) (EVar "scope")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "$setRef") (EVar "ms")) (EBinOp "::" (EVar "b") (EUnOp "!" (EVar "ms"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "declNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declNames" ((PCon "DTypeSig" PWild PWild (PVar "ty") PWild)) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "declNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty"))) true))) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "declNames" ((PRec "DData" ((rf "dataCtors" None) (rf "dataDerives" None)) true)) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "variantNames")) (EVar "dataCtors")) (EApp (EApp (EVar "map") (EVar "deriveRefName")) (EVar "dataDerives"))))
(DFunDef false "declNames" ((PRec "DNewtype" ((rf "newtypeFieldTy" None) (rf "newtypeDerives" None)) true)) (EBinOp "++" (EApp (EVar "tyNames") (EVar "newtypeFieldTy")) (EApp (EApp (EVar "map") (EVar "deriveRefName")) (EVar "newtypeDerives"))))
(DFunDef false "declNames" ((PRec "DTypeAlias" ((rf "tyAliasRhs" None)) true)) (EApp (EVar "tyNames") (EVar "tyAliasRhs")))
(DFunDef false "declNames" ((PRec "DInterface" ((rf "supers" None) (rf "methods" None)) true)) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "superName")) (EVar "supers")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodNames")) (EVar "methods"))))
(DFunDef false "declNames" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None)) true)) (EBinOp "::" (EVar "iface") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "tyNames")) (EVar "tys")) (EApp (EApp (EVar "flatMap") (EVar "requireNames")) (EVar "reqs")))))
(DFunDef false "declNames" (PWild) (EListLit))
(DTypeSig false "variantNames" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "variantNames" ((PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EVar "flatMap") (EVar "tyNames")) (EVar "tys")))
(DFunDef false "variantNames" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EVar "flatMap") (EVar "fieldNames")) (EVar "fields")))
(DTypeSig false "fieldNames" (TyFun (TyCon "Field") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldNames" ((PCon "Field" PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DTypeSig false "superName" (TyFun (TyCon "Super") (TyCon "String")))
(DFunDef false "superName" ((PRec "Super" ((rf "superHead" None)) true)) (EVar "superHead"))
(DTypeSig false "ifaceMethodNames" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EApp (EVar "tyNames") (EVar "ty")))
(DTypeSig false "requireNames" (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requireNames" ((PRec "Require" ((rf "requireHead" None) (rf "requireArgs" None)) true)) (EBinOp "::" (EVar "requireHead") (EApp (EApp (EVar "flatMap") (EVar "tyNames")) (EVar "requireArgs"))))
(DTypeSig false "constraintNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintNames" ((PRec "Constraint" ((rf "constraintHead" None) (rf "constraintArgs" None)) true)) (EBinOp "::" (EVar "constraintHead") (EApp (EApp (EVar "flatMap") (EVar "tyNames")) (EVar "constraintArgs"))))
(DTypeSig false "tyNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyNames" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) true)) (EListLit (EVar "n")))
(DFunDef false "tyNames" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyNames" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "tyNames") (EVar "f")) (EApp (EVar "tyNames") (EVar "x"))))
(DFunDef false "tyNames" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyNames") (EVar "a")) (EApp (EVar "tyNames") (EVar "b"))))
(DFunDef false "tyNames" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "tyNames")) (EVar "ts")))
(DFunDef false "tyNames" ((PCon "TyEffect" (PVar "es") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "effLabel")) (EVar "es")) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "constraintNames")) (EVar "cs")) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyNamed" PWild (PVar "t") (PVar "eff"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "effLabel")) (EApp (EVar "toList") (EVar "eff"))) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBinOp "++" (EApp (EVar "qualTermLabels") (EVar "terms")) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyRow" (PVar "es") PWild PWild)) (EApp (EApp (EVar "map") (EVar "effLabel")) (EVar "es")))
(DFunDef false "tyNames" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DTypeSig false "effLabel" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "effLabel" ((PVar "a")) (EFieldAccess (EVar "a") "eatLabel"))
(DTypeSig false "ownerNames" (TyFun (TyCon "BodyOwner") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownerNames" ((PCon "OwnerClause" PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "ownerNames" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "ownerNames" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "ownerNames" ((PCon "OwnerTest" PWild)) (EListLit))
(DFunDef false "ownerNames" ((PCon "OwnerProp" PWild (PVar "params"))) (EApp (EApp (EVar "flatMap") (EVar "propParamNames")) (EVar "params")))
(DFunDef false "ownerNames" ((PCon "OwnerLetGroup" PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DTypeSig false "propParamNames" (TyFun (TyCon "PropParam") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propParamNames" ((PCon "PropParam" PWild PWild PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DTypeSig false "leafNames" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leafNames" ((PCon "EAnnot" PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "leafNames" ((PCon "EHeadAnnot" PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "leafNames" ((PCon "ERecordCreate" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "EVariantUpdate" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "EMapLit" (PVar "n") PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "ESetLit" (PVar "n") PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "EBinOp" (PVar "op") PWild PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "leafNames" ((PCon "EUnOp" (PVar "op") PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "leafNames" ((PCon "EInfix" (PVar "op") PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "leafNames" ((PCon "ESection" (PVar "s"))) (EApp (EVar "sectionNames") (EVar "s")))
(DFunDef false "leafNames" (PWild) (EListLit))
(DTypeSig false "sectionNames" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionNames" ((PCon "SecBare" (PVar "op") PWild)) (EListLit (EVar "op")))
(DFunDef false "sectionNames" ((PCon "SecRight" (PVar "op") PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "sectionNames" ((PCon "SecLeft" PWild (PVar "op") PWild)) (EListLit (EVar "op")))
(DTypeSig false "patNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patNames" ((PCon "PCon" (PVar "n") PWild (PVar "ps"))) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps"))))
(DFunDef false "patNames" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patNames") (EVar "a")) (EApp (EVar "patNames") (EVar "b"))))
(DFunDef false "patNames" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "patNames" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "patNames" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patNames") (EVar "p")))
(DFunDef false "patNames" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "patNames" ((PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "flatMap") (EVar "recFieldNames")) (EVar "fields"))))
(DFunDef false "patNames" ((PCon "PAnn" (PVar "p") (PVar "ty"))) (EBinOp "++" (EApp (EVar "patNames") (EVar "p")) (EApp (EVar "tyNames") (EVar "ty"))))
(DFunDef false "patNames" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))
(DTypeSig false "recFieldNames" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recFieldNames" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patNames") (EVar "p")))
(DFunDef false "recFieldNames" (PWild) (EListLit))
(DTypeSig true "buildScopes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "FileScopes")))
(DFunDef false "buildScopes" ((PVar "decls")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EVar "map") (EVar "bareDecl")) (EVar "decls"))) (DoLet false false (PVar "w") (EApp (EApp (EApp (EApp (EApp (EVar "W") (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EListLit)))) (DoLet false false (PVar "imports") (EApp (EApp (EVar "mintTable") (EVar "w")) (EApp (EApp (EVar "flatMap") (EVar "importSites")) (EVar "prog")))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "mintTable") (EVar "w")) (EApp (EApp (EVar "flatMap") (EVar "topSites")) (EVar "prog")))) (DoLet false false (PVar "scope") (ERecordCreate "Scope" ((fa "scRecent" (EListLit)) (fa "scOuter" (EVar "omEmpty")) (fa "scTops" (EVar "tops")) (fa "scImports" (EVar "imports"))))) (DoExpr (EApp (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "scope")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "finish") (EVar "w")) (EApp (EApp (EVar "flatMap") (EVar "wildPaths")) (EVar "prog"))))))
(DTypeSig false "finish" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "FileScopes"))))
(DFunDef false "finish" ((PCon "W" (PVar "bs") (PVar "us") (PVar "alts") PWild (PVar "ms")) (PVar "wild")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "reverseL") (EUnOp "!" (EVar "bs")))) (DoLet false false (PVar "uses") (EApp (EVar "reverseL") (EUnOp "!" (EVar "us")))) (DoLet false false (PVar "sites") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "counts") (EApp (EApp (EVar "arrayMake") (EApp (EVar "length") (EVar "binders"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "setUseSite") (EVar "sites"))) (EVar "uses"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "setBinderSite") (EVar "sites"))) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "setAltSite") (EVar "sites"))) (EApp (EVar "reverseL") (EUnOp "!" (EVar "alts"))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "countUse") (EVar "counts"))) (EVar "uses"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "countBinder") (EVar "counts"))) (EUnOp "!" (EVar "ms")))) (DoExpr (ERecordCreate "FileScopes" ((fa "fsBinders" (EVar "binders")) (fa "fsUses" (EVar "uses")) (fa "fsWild" (EVar "wild")) (fa "fsSites" (EVar "sites")) (fa "fsCounts" (EVar "counts")))))))
(DTypeSig false "setUseSite" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder")) (TyFun (TyCon "Use") (TyCon "Unit"))))
(DFunDef false "setUseSite" ((PVar "m") (PRec "Use" ((rf "useSite" (PVar "loc")) (rf "useBinder" (PCon "Some" (PVar "b")))) true)) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "siteKey") (EVar "loc"))) (EVar "b")) (EVar "m")))
(DFunDef false "setUseSite" (PWild PWild) (ELit LUnit))
(DTypeSig false "setBinderSite" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder")) (TyFun (TyCon "Binder") (TyCon "Unit"))))
(DFunDef false "setBinderSite" ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "siteKey") (EFieldAccess (EVar "b") "binderSpan"))) (EVar "b")) (EVar "m")))
(DTypeSig false "setAltSite" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder")) (TyFun (TyTuple (TyCon "Loc") (TyCon "Binder")) (TyCon "Unit"))))
(DFunDef false "setAltSite" ((PVar "m") (PTuple (PVar "loc") (PVar "b"))) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "siteKey") (EVar "loc"))) (EVar "b")) (EVar "m")))
(DTypeSig false "countBinder" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Binder") (TyCon "Unit"))))
(DFunDef false "countBinder" ((PVar "m") (PVar "b")) (EApp (EApp (EVar "bump") (EVar "m")) (EFieldAccess (EVar "b") "binderId")))
(DTypeSig false "countUse" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Use") (TyCon "Unit"))))
(DFunDef false "countUse" ((PVar "m") (PRec "Use" ((rf "useBinder" (PCon "Some" (PVar "b")))) true)) (EApp (EApp (EVar "bump") (EVar "m")) (EFieldAccess (EVar "b") "binderId")))
(DFunDef false "countUse" (PWild PWild) (ELit LUnit))
(DTypeSig false "bump" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "bump" ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "arraySet") (EVar "i")) (EBinOp "+" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "arrayGet") (EVar "i")) (EVar "m"))) (ELit (LInt 1)))) (EVar "m")))
(DTypeSig false "importSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "importSites" ((PCon "DUse" PWild (PCon "UseGroup" (PVar "path") (PVar "members")) PWild)) (EApp (EApp (EVar "map") (EApp (EVar "importSite") (EVar "path"))) (EVar "members")))
(DFunDef false "importSites" (PWild) (EListLit))
(DTypeSig false "importSite" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UseMember") (TyCon "Site"))))
(DFunDef false "importSite" ((PVar "path") (PCon "UseMember" (PVar "n") PWild (PVar "loc") (PVar "alias"))) (EApp (EApp (EApp (EApp (EApp (EVar "Site") (EApp (EApp (EVar "optionOr") (EVar "n")) (EVar "alias"))) (EVar "loc")) (EVar "BImport")) (EVar "path")) (EVar "n")))
(DTypeSig false "wildPaths" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildPaths" ((PCon "DUse" PWild (PCon "UseWild" (PVar "path")) PWild)) (EListLit (EVar "path")))
(DFunDef false "wildPaths" (PWild) (EListLit))
(DTypeSig false "topSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "topSites" ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "site") PWild)) (EListLit (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "site")) (EVar "BTopLevel"))))
(DFunDef false "topSites" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n")) (rf "edLoc" (PVar "l"))) true))) (EListLit (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "l")) (EVar "BTopLevel"))))
(DFunDef false "topSites" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (EApp (EVar "letBindSite") (EVar "BLetGroup"))) (EVar "binds")))
(DFunDef false "topSites" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodSite")) (EVar "methods")))
(DFunDef false "topSites" (PWild) (EListLit))
(DTypeSig false "ifaceMethodSite" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ifaceMethodSite" ((PCon "IfaceMethod" (PVar "n") PWild PWild (PVar "loc"))) (EListLit (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EApp (EApp (EVar "optionOr") (EVar "noDeclLoc")) (EVar "loc"))) (EVar "BTopLevel"))))
(DTypeSig false "plainSite" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderKind") (TyCon "Site")))))
(DFunDef false "plainSite" ((PVar "n") (PVar "loc") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "Site") (EVar "n")) (EVar "loc")) (EVar "k")) (EListLit)) (ELit (LString ""))))
(DTypeSig false "letBindSite" (TyFun (TyCon "BinderKind") (TyFun (TyCon "LetBind") (TyCon "Site"))))
(DFunDef false "letBindSite" ((PVar "k") (PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "loc")) (EVar "k")))
(DData Public "SiteKind" () ((variant "SitePlain" (ConPos)) (variant "SitePun" (ConPos)) (variant "SiteAs" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SiteKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SitePlain") (PCon "SitePlain")) () (EVar "True")) (arm (PTuple (PCon "SitePun") (PCon "SitePun")) () (EVar "True")) (arm (PTuple (PCon "SiteAs") (PCon "SiteAs")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "NameSite" () ((variant "NameSite" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "SiteKind")))) ())
(DTypeSig true "patNameSites" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "patNameSites" ((PCon "PVar" (PVar "x") (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "NameSite") (EVar "x")) (EVar "l")) (EVar "SitePlain")))))
(DFunDef false "patNameSites" ((PCon "PWild")) (EListLit))
(DFunDef false "patNameSites" ((PCon "PLit" PWild)) (EListLit))
(DFunDef false "patNameSites" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patNameSites") (EVar "a")) (EApp (EVar "patNameSites") (EVar "b"))))
(DFunDef false "patNameSites" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EBinOp "::" (EApp (EApp (EApp (EVar "NameSite") (EVar "x")) (EVar "l")) (EVar "SiteAs")) (EApp (EVar "patNameSites") (EVar "p"))))
(DFunDef false "patNameSites" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PRng" PWild PWild PWild)) (EListLit))
(DFunDef false "patNameSites" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EVar "recFieldNameSites")) (EVar "fields")))
(DFunDef false "patNameSites" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patNameSites") (EVar "p")))
(DTypeSig false "recFieldNameSites" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "recFieldNameSites" ((PCon "RecPatField" (PVar "name") (PVar "l") PWild (PCon "None"))) (EListLit (EApp (EApp (EApp (EVar "NameSite") (EVar "name")) (EVar "l")) (EVar "SitePun"))))
(DFunDef false "recFieldNameSites" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patNameSites") (EVar "p")))
(DTypeSig true "ownerNameSites" (TyFun (TyCon "BodyOwner") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "ownerNameSites" ((PCon "OwnerClause" PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "ownerNameSites" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "ownerNameSites" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "ownerNameSites" ((PCon "OwnerTest" PWild)) (EListLit))
(DFunDef false "ownerNameSites" ((PCon "OwnerProp" PWild (PVar "params"))) (EApp (EApp (EVar "map") (EVar "propParamNameSite")) (EVar "params")))
(DFunDef false "ownerNameSites" ((PCon "OwnerLetGroup" PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DTypeSig false "propParamNameSite" (TyFun (TyCon "PropParam") (TyCon "NameSite")))
(DFunDef false "propParamNameSite" ((PCon "PropParam" (PVar "n") (PVar "l") PWild PWild)) (EApp (EApp (EApp (EVar "NameSite") (EVar "n")) (EVar "l")) (EVar "SitePlain")))
(DTypeSig false "binderSite" (TyFun (TyCon "BinderKind") (TyFun (TyCon "NameSite") (TyCon "Site"))))
(DFunDef false "binderSite" ((PVar "k") (PCon "NameSite" (PVar "n") (PVar "l") PWild)) (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "l")) (EVar "k")))
(DTypeSig false "patSites" (TyFun (TyCon "BinderKind") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "patSites" ((PVar "k") (PVar "p")) (EApp (EApp (EVar "map") (EApp (EVar "binderSite") (EVar "k"))) (EApp (EVar "patNameSites") (EVar "p"))))
(DTypeSig false "ownerSites" (TyFun (TyCon "BodyOwner") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ownerSites" ((PVar "owner")) (EApp (EApp (EVar "map") (EApp (EVar "binderSite") (EVar "BParam"))) (EApp (EVar "ownerNameSites") (EVar "owner"))))
(DTypeSig false "recentLevels" (TyCon "Int"))
(DFunDef false "recentLevels" () (ELit (LInt 8)))
(DTypeSig false "shortLevel" (TyCon "Int"))
(DFunDef false "shortLevel" () (ELit (LInt 8)))
(DTypeSig false "enter" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyCon "Scope") (TyCon "Scope")))))
(DFunDef false "enter" (PWild (PList) (PVar "scope")) (EVar "scope"))
(DFunDef false "enter" ((PVar "w") (PVar "sites") (PVar "scope")) (EIf (EApp (EApp (EVar "longerThan") (EVar "shortLevel")) (EVar "sites")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "values") (EApp (EApp (EVar "mintTable") (EVar "w")) (EVar "sites")))) (DoExpr (ERecordUpdate (EVar "scope") ((fa "scRecent" (EListLit)) (fa "scOuter" (EApp (EApp (EVar "indexLevel") (EVar "level")) (EApp (EVar "outerWithRecent") (EVar "scope")))))))) (EIf (EApp (EApp (EVar "longerThan") (EBinOp "-" (EVar "recentLevels") (ELit (LInt 1)))) (EFieldAccess (EVar "scope") "scRecent")) (ERecordUpdate (EVar "scope") ((fa "scRecent" (EListLit (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EListLit)) (EVar "sites")))) (fa "scOuter" (EApp (EVar "outerWithRecent") (EVar "scope"))))) (EIf (EVar "otherwise") (ERecordUpdate (EVar "scope") ((fa "scRecent" (EBinOp "::" (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EListLit)) (EVar "sites")) (EFieldAccess (EVar "scope") "scRecent"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "outerWithRecent" (TyFun (TyCon "Scope") (TyApp (TyCon "OrdMap") (TyCon "Binder"))))
(DFunDef false "outerWithRecent" ((PVar "scope")) (EApp (EApp (EApp (EVar "foldRight") (EVar "indexLevel")) (EFieldAccess (EVar "scope") "scOuter")) (EFieldAccess (EVar "scope") "scRecent")))
(DTypeSig false "indexLevel" (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Binder")) (TyApp (TyCon "OrdMap") (TyCon "Binder")))))
(DFunDef false "indexLevel" ((PVar "level") (PVar "outer")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "binderName")) (EVar "b")) (EVar "m")))) (EVar "outer")) (EVar "level")))
(DTypeSig false "mintTable" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder")))))
(DFunDef false "mintTable" ((PVar "w") (PVar "sites")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "mintInto") (EVar "w")) (EVar "index"))) (EVar "sites"))) (DoExpr (EVar "index"))))
(DTypeSig false "mintInto" (TyFun (TyCon "W") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder")) (TyFun (TyCon "Site") (TyCon "Unit")))))
(DFunDef false "mintInto" ((PVar "w") (PVar "index") (PCon "Site" (PVar "n") (PVar "l") (PVar "k") (PVar "from") (PVar "origin"))) (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EVar "index")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EVar "pushAlt") (EVar "w")) (EVar "l")) (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mintOne") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "k")) (EVar "from")) (EVar "origin"))) (EVar "index")))))
(DTypeSig false "mintLevel" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Binder"))))))
(DFunDef false "mintLevel" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "mintLevel" ((PVar "w") (PVar "acc") (PCons (PCon "Site" (PVar "n") (PVar "l") (PVar "k") (PVar "from") (PVar "origin")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "findBinder") (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushAlt") (EVar "w")) (EVar "l")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EVar "acc")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mintOne") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "k")) (EVar "from")) (EVar "origin")) (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "pushAlt" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Binder") (TyCon "Unit")))))
(DFunDef false "pushAlt" ((PCon "W" PWild PWild (PVar "alts") PWild PWild) (PVar "l") (PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "alts")) (EBinOp "::" (ETuple (EVar "l") (EVar "b")) (EUnOp "!" (EVar "alts")))))
(DTypeSig false "mintOne" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderKind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Binder"))))))))
(DFunDef false "mintOne" ((PCon "W" (PVar "bs") PWild PWild (PVar "counter") PWild) (PVar "n") (PVar "l") (PVar "k") (PVar "from") (PVar "origin")) (EBlock (DoLet false false (PVar "id") (EUnOp "!" (EVar "counter"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EVar "id") (ELit (LInt 1))))) (DoLet false false (PVar "b") (ERecordCreate "Binder" ((fa "binderName" (EVar "n")) (fa "binderKind" (EVar "k")) (fa "binderSpan" (EVar "l")) (fa "binderId" (EVar "id")) (fa "binderFrom" (EVar "from")) (fa "binderOrigin" (EVar "origin"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bs")) (EBinOp "::" (EVar "b") (EUnOp "!" (EVar "bs"))))) (DoExpr (EVar "b"))))
(DTypeSig false "findBinder" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "findBinder" ((PVar "n")) (EApp (EVar "find") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderName") (EVar "n")))))
(DTypeSig false "lookupScope" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "lookupScope" ((PVar "n") (PVar "scope")) (ELetGroup ((lgb "lookupRecent" (clause ((PCons (PVar "level") (PVar "rest"))) (EMatch (EApp (EApp (EVar "findBinder") (EVar "n")) (EVar "level")) (arm (PCon "None") () (EApp (EVar "lookupRecent") (EVar "rest"))) (arm (PVar "found") () (EVar "found")))) (clause ((PList)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scOuter")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "scTops")) (arm (PCon "None") () (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "scImports"))) (arm (PVar "found") () (EVar "found")))) (arm (PVar "found") () (EVar "found")))))) (EApp (EVar "lookupRecent") (EFieldAccess (EVar "scope") "scRecent"))))
(DTypeSig false "noteUse" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "noteUse" ((PCon "W" PWild (PVar "us") PWild PWild PWild) (PVar "scope") (PVar "loc") (PVar "n")) (EApp (EApp (EVar "$setRef") (EVar "us")) (EBinOp "::" (ERecordCreate "Use" ((fa "useName" (EVar "n")) (fa "useSite" (EVar "loc")) (fa "useBinder" (EApp (EApp (EVar "lookupScope") (EVar "n")) (EVar "scope"))))) (EUnOp "!" (EVar "us")))))
(DTypeSig false "walkDecls" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "walkDecls" ((PVar "w") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "declNames") (EVar "d")))) (DoExpr (EApp (EApp (EApp (EVar "walkBodies") (EVar "w")) (EVar "scope")) (EApp (EVar "declBodies") (EVar "d")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkBodies" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyCon "Unit")))))
(DFunDef false "walkBodies" ((PVar "w") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "ownerNames") (EVar "owner")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EVar "ownerSites") (EVar "owner"))) (EVar "scope"))) (EVar "noDeclLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkExpr" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "l")) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "l")) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EVar" (PVar "n"))) (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "n")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patSites") (EVar "BLambda"))) (EVar "ps"))) (EVar "scope"))) (EVar "loc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "p") (PVar "rhs") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BLet")) (EVar "p"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "letRhsScope") (EVar "isRec")) (EVar "inner")) (EVar "scope"))) (EVar "loc")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "inner")) (EVar "loc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "scope1") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "map") (EApp (EVar "letBindSite") (EVar "BWhere"))) (EVar "binds"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "scope1")) (EVar "loc")) (EApp (EApp (EVar "flatMap") (EVar "letBindClauses")) (EVar "binds")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "loc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "arms")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "walkGuardArms") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "arms")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "leafNames") (EVar "e")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DTypeSig false "letRhsScope" (TyFun (TyCon "Bool") (TyFun (TyCon "Scope") (TyFun (TyCon "Scope") (TyCon "Scope")))))
(DFunDef false "letRhsScope" ((PVar "isRec") (PVar "inner") (PVar "scope")) (EIf (EVar "isRec") (EVar "inner") (EVar "scope")))
(DTypeSig false "letBindClauses" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "FunClause"))))
(DFunDef false "letBindClauses" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EVar "clauses"))
(DTypeSig false "walkEach" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Unit"))))))
(DFunDef false "walkEach" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "e") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkClauses" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "ps") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "flatMap") (EVar "patNames")) (EVar "ps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patSites") (EVar "BParam"))) (EVar "ps"))) (EVar "scope"))) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkArms" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit"))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoLet false false (PVar "scope1") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BMatchArm")) (EVar "p"))) (EVar "scope"))) (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope1")) (EVar "loc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuardArms" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Unit"))))))
(DFunDef false "walkGuardArms" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuards" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Scope"))))))
(DFunDef false "walkGuards" ((PVar "w") (PVar "scope0") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BMatchArm")) (EVar "p"))) (EVar "scope"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit"))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "scope0") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "scope") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BDoBind")) (EVar "p"))) (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BLet")) (EVar "p"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "letRhsScope") (EVar "isRec")) (EVar "inner")) (EVar "scope"))) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "inner")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walkAssign") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "walkAssign" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))))
(DFunDef false "walkAssign" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "x") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "Arm" true) (mem "Constraint" true) (mem "EffAtomTy" true) (mem "Field" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "Variant" true) (mem "ConPayload" true) (mem "deriveRefName" false) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true) (mem "UseMember" true) (mem "UsePath" true) (mem "bareDecl" false) (mem "noDeclLoc" false) (mem "qualTermLabels" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("array") ((mem "make" false "arrayMake") (mem "get" false "arrayGet") (mem "setInPlace" false "arraySet"))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "get" false) (mem "values" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "longerThan" false) (mem "reverseL" false) (mem "startsWith" false))))
(DData Public "BinderKind" () ((variant "BParam" (ConPos)) (variant "BLet" (ConPos)) (variant "BLambda" (ConPos)) (variant "BMatchArm" (ConPos)) (variant "BDoBind" (ConPos)) (variant "BWhere" (ConPos)) (variant "BLetGroup" (ConPos)) (variant "BImport" (ConPos)) (variant "BTopLevel" (ConPos))) ())
(DImpl true "Eq" ((TyCon "BinderKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BParam") (PCon "BParam")) () (EVar "True")) (arm (PTuple (PCon "BLet") (PCon "BLet")) () (EVar "True")) (arm (PTuple (PCon "BLambda") (PCon "BLambda")) () (EVar "True")) (arm (PTuple (PCon "BMatchArm") (PCon "BMatchArm")) () (EVar "True")) (arm (PTuple (PCon "BDoBind") (PCon "BDoBind")) () (EVar "True")) (arm (PTuple (PCon "BWhere") (PCon "BWhere")) () (EVar "True")) (arm (PTuple (PCon "BLetGroup") (PCon "BLetGroup")) () (EVar "True")) (arm (PTuple (PCon "BImport") (PCon "BImport")) () (EVar "True")) (arm (PTuple (PCon "BTopLevel") (PCon "BTopLevel")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "BinderKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "BParam") () (ELit (LString "BParam"))) (arm (PCon "BLet") () (ELit (LString "BLet"))) (arm (PCon "BLambda") () (ELit (LString "BLambda"))) (arm (PCon "BMatchArm") () (ELit (LString "BMatchArm"))) (arm (PCon "BDoBind") () (ELit (LString "BDoBind"))) (arm (PCon "BWhere") () (ELit (LString "BWhere"))) (arm (PCon "BLetGroup") () (ELit (LString "BLetGroup"))) (arm (PCon "BImport") () (ELit (LString "BImport"))) (arm (PCon "BTopLevel") () (ELit (LString "BTopLevel")))))))
(DData Public "Binder" () ((variant "Binder" (ConNamed (field "binderName" (TyCon "String")) (field "binderKind" (TyCon "BinderKind")) (field "binderSpan" (TyCon "Loc")) (field "binderId" (TyCon "Int")) (field "binderFrom" (TyApp (TyCon "List") (TyCon "String"))) (field "binderOrigin" (TyCon "String"))))) ())
(DData Public "Use" () ((variant "Use" (ConNamed (field "useName" (TyCon "String")) (field "useSite" (TyCon "Loc")) (field "useBinder" (TyApp (TyCon "Option") (TyCon "Binder")))))) ())
(DData Abstract "FileScopes" () ((variant "FileScopes" (ConNamed (field "fsBinders" (TyApp (TyCon "List") (TyCon "Binder"))) (field "fsUses" (TyApp (TyCon "List") (TyCon "Use"))) (field "fsWild" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (field "fsSites" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder"))) (field "fsCounts" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DData Private "W" () ((variant "W" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Binder"))) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Use"))) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Binder")))) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Binder")))))) ())
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scRecent" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Binder")))) (field "scOuter" (TyApp (TyCon "OrdMap") (TyCon "Binder"))) (field "scTops" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder"))) (field "scImports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder")))))) ())
(DData Private "Site" () ((variant "Site" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderKind") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) ())
(DTypeSig false "siteKey" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "siteKey" ((PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild)) (EBinOp "+" (EBinOp "*" (EVar "l") (ELit (LInt 4294967296))) (EVar "c")))
(DTypeSig true "binderOf" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "binderOf" ((PVar "fs") (PVar "loc")) (EApp (EApp (EVar "get") (EApp (EVar "siteKey") (EVar "loc"))) (EFieldAccess (EVar "fs") "fsSites")))
(DTypeSig true "wildImports" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildImports" ((PVar "fs")) (EFieldAccess (EVar "fs") "fsWild"))
(DTypeSig true "usesNamedIn" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Use")))))))
(DFunDef false "usesNamedIn" ((PVar "fs") (PVar "fromLine") (PVar "toLine") (PVar "name")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "u") "useName") (EVar "name")) (EApp (EApp (EApp (EVar "lineWithin") (EVar "fromLine")) (EVar "toLine")) (EFieldAccess (EVar "u") "useSite"))))) (EFieldAccess (EVar "fs") "fsUses")))
(DTypeSig true "bindersNamedIn" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Binder")))))))
(DFunDef false "bindersNamedIn" ((PVar "fs") (PVar "fromLine") (PVar "toLine") (PVar "name")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderName") (EVar "name")) (EApp (EApp (EApp (EVar "lineWithin") (EVar "fromLine")) (EVar "toLine")) (EFieldAccess (EVar "b") "binderSpan"))))) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig true "namesOf" (TyFun (TyCon "FileScopes") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "namesOf" ((PVar "fs")) (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "binderName"))) (EFieldAccess (EVar "fs") "fsBinders")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "useName"))) (EFieldAccess (EVar "fs") "fsUses")))) (EVar "omEmpty")))
(DTypeSig true "bindersNamed" (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Binder")))))
(DFunDef false "bindersNamed" ((PVar "fs") (PVar "name")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderName") (EVar "name")))) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig false "lineWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyCon "Bool")))))
(DFunDef false "lineWithin" ((PVar "lo") (PVar "hi") (PCon "Loc" PWild (PVar "l") PWild PWild PWild)) (EBinOp "&&" (EBinOp "<=" (EVar "lo") (EVar "l")) (EBinOp "<=" (EVar "l") (EVar "hi"))))
(DTypeSig true "isLocalBinder" (TyFun (TyCon "Binder") (TyCon "Bool")))
(DFunDef false "isLocalBinder" ((PVar "binder")) (EApp (EVar "localKind") (EFieldAccess (EVar "binder") "binderKind")))
(DTypeSig true "localBinders" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "localBinders" ((PVar "fs")) (EApp (EApp (EMethodRef "filter") (EVar "isLocalBinder")) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig false "localKind" (TyFun (TyCon "BinderKind") (TyCon "Bool")))
(DFunDef false "localKind" ((PCon "BImport")) (EVar "False"))
(DFunDef false "localKind" ((PCon "BTopLevel")) (EVar "False"))
(DFunDef false "localKind" ((PCon "BLetGroup")) (EVar "False"))
(DFunDef false "localKind" ((PCon "BParam")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BLet")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BLambda")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BMatchArm")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BDoBind")) (EVar "True"))
(DFunDef false "localKind" ((PCon "BWhere")) (EVar "True"))
(DTypeSig false "useCount" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Binder") (TyCon "Int"))))
(DFunDef false "useCount" ((PVar "fs") (PVar "b")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "arrayGet") (EFieldAccess (EVar "b") "binderId")) (EFieldAccess (EVar "fs") "fsCounts"))))
(DTypeSig true "unusedBinders" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "unusedBinders" ((PVar "fs")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "b")) (EApp (EVar "not") (EApp (EVar "isDiscard") (EFieldAccess (EVar "b") "binderName")))) (EBinOp "==" (EApp (EApp (EVar "useCount") (EVar "fs")) (EVar "b")) (ELit (LInt 0)))))) (EFieldAccess (EVar "fs") "fsBinders")))
(DTypeSig false "isDiscard" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDiscard" ((PVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "_"))) (EVar "name")))
(DTypeSig true "importUses" (TyFun (TyCon "FileScopes") (TyApp (TyCon "List") (TyTuple (TyCon "Binder") (TyCon "Int")))))
(DFunDef false "importUses" ((PVar "fs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EApp (EVar "useCount") (EVar "fs")) (EVar "b"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")))) (EFieldAccess (EVar "fs") "fsBinders"))))
(DTypeSig false "noteMentions" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "noteMentions" ((PVar "w") (PVar "scope") (PVar "names")) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "noteMention") (EVar "w")) (EVar "scope"))) (EVar "names")))
(DTypeSig false "noteMention" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteMention" ((PCon "W" PWild PWild PWild PWild (PVar "ms")) (PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupScope") (EVar "n")) (EVar "scope")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "$setRef") (EVar "ms")) (EBinOp "::" (EVar "b") (EUnOp "!" (EVar "ms"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "declNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declNames" ((PCon "DTypeSig" PWild PWild (PVar "ty") PWild)) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "declNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty"))) true))) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "declNames" ((PRec "DData" ((rf "dataCtors" None) (rf "dataDerives" None)) true)) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "variantNames")) (EVar "dataCtors")) (EApp (EApp (EMethodRef "map") (EVar "deriveRefName")) (EVar "dataDerives"))))
(DFunDef false "declNames" ((PRec "DNewtype" ((rf "newtypeFieldTy" None) (rf "newtypeDerives" None)) true)) (EBinOp "++" (EApp (EVar "tyNames") (EVar "newtypeFieldTy")) (EApp (EApp (EMethodRef "map") (EVar "deriveRefName")) (EVar "newtypeDerives"))))
(DFunDef false "declNames" ((PRec "DTypeAlias" ((rf "tyAliasRhs" None)) true)) (EApp (EVar "tyNames") (EVar "tyAliasRhs")))
(DFunDef false "declNames" ((PRec "DInterface" ((rf "supers" None) (rf "methods" None)) true)) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "superName")) (EVar "supers")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodNames")) (EVar "methods"))))
(DFunDef false "declNames" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None)) true)) (EBinOp "::" (EVar "iface") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "tyNames")) (EVar "tys")) (EApp (EApp (EDictApp "flatMap") (EVar "requireNames")) (EVar "reqs")))))
(DFunDef false "declNames" (PWild) (EListLit))
(DTypeSig false "variantNames" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "variantNames" ((PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EDictApp "flatMap") (EVar "tyNames")) (EVar "tys")))
(DFunDef false "variantNames" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EDictApp "flatMap") (EVar "fieldNames")) (EVar "fields")))
(DTypeSig false "fieldNames" (TyFun (TyCon "Field") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldNames" ((PCon "Field" PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DTypeSig false "superName" (TyFun (TyCon "Super") (TyCon "String")))
(DFunDef false "superName" ((PRec "Super" ((rf "superHead" None)) true)) (EVar "superHead"))
(DTypeSig false "ifaceMethodNames" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EApp (EVar "tyNames") (EVar "ty")))
(DTypeSig false "requireNames" (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requireNames" ((PRec "Require" ((rf "requireHead" None) (rf "requireArgs" None)) true)) (EBinOp "::" (EVar "requireHead") (EApp (EApp (EDictApp "flatMap") (EVar "tyNames")) (EVar "requireArgs"))))
(DTypeSig false "constraintNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintNames" ((PRec "Constraint" ((rf "constraintHead" None) (rf "constraintArgs" None)) true)) (EBinOp "::" (EVar "constraintHead") (EApp (EApp (EDictApp "flatMap") (EVar "tyNames")) (EVar "constraintArgs"))))
(DTypeSig false "tyNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyNames" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) true)) (EListLit (EVar "n")))
(DFunDef false "tyNames" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyNames" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "tyNames") (EVar "f")) (EApp (EVar "tyNames") (EVar "x"))))
(DFunDef false "tyNames" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyNames") (EVar "a")) (EApp (EVar "tyNames") (EVar "b"))))
(DFunDef false "tyNames" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "tyNames")) (EVar "ts")))
(DFunDef false "tyNames" ((PCon "TyEffect" (PVar "es") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "effLabel")) (EVar "es")) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "constraintNames")) (EVar "cs")) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyNamed" PWild (PVar "t") (PVar "eff"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "effLabel")) (EApp (EMethodRef "toList") (EVar "eff"))) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBinOp "++" (EApp (EVar "qualTermLabels") (EVar "terms")) (EApp (EVar "tyNames") (EVar "t"))))
(DFunDef false "tyNames" ((PCon "TyRow" (PVar "es") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "effLabel")) (EVar "es")))
(DFunDef false "tyNames" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DTypeSig false "effLabel" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "effLabel" ((PVar "a")) (EFieldAccess (EVar "a") "eatLabel"))
(DTypeSig false "ownerNames" (TyFun (TyCon "BodyOwner") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownerNames" ((PCon "OwnerClause" PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "ownerNames" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "ownerNames" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "ownerNames" ((PCon "OwnerTest" PWild)) (EListLit))
(DFunDef false "ownerNames" ((PCon "OwnerProp" PWild (PVar "params"))) (EApp (EApp (EDictApp "flatMap") (EVar "propParamNames")) (EVar "params")))
(DFunDef false "ownerNames" ((PCon "OwnerLetGroup" PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DTypeSig false "propParamNames" (TyFun (TyCon "PropParam") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propParamNames" ((PCon "PropParam" PWild PWild PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DTypeSig false "leafNames" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leafNames" ((PCon "EAnnot" PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "leafNames" ((PCon "EHeadAnnot" PWild (PVar "ty"))) (EApp (EVar "tyNames") (EVar "ty")))
(DFunDef false "leafNames" ((PCon "ERecordCreate" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "EVariantUpdate" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "EMapLit" (PVar "n") PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "ESetLit" (PVar "n") PWild)) (EListLit (EVar "n")))
(DFunDef false "leafNames" ((PCon "EBinOp" (PVar "op") PWild PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "leafNames" ((PCon "EUnOp" (PVar "op") PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "leafNames" ((PCon "EInfix" (PVar "op") PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "leafNames" ((PCon "ESection" (PVar "s"))) (EApp (EVar "sectionNames") (EVar "s")))
(DFunDef false "leafNames" (PWild) (EListLit))
(DTypeSig false "sectionNames" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionNames" ((PCon "SecBare" (PVar "op") PWild)) (EListLit (EVar "op")))
(DFunDef false "sectionNames" ((PCon "SecRight" (PVar "op") PWild PWild)) (EListLit (EVar "op")))
(DFunDef false "sectionNames" ((PCon "SecLeft" PWild (PVar "op") PWild)) (EListLit (EVar "op")))
(DTypeSig false "patNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patNames" ((PCon "PCon" (PVar "n") PWild (PVar "ps"))) (EBinOp "::" (EVar "n") (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps"))))
(DFunDef false "patNames" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patNames") (EVar "a")) (EApp (EVar "patNames") (EVar "b"))))
(DFunDef false "patNames" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "patNames" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "patNames" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patNames") (EVar "p")))
(DFunDef false "patNames" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))
(DFunDef false "patNames" ((PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EBinOp "::" (EVar "n") (EApp (EApp (EDictApp "flatMap") (EVar "recFieldNames")) (EVar "fields"))))
(DFunDef false "patNames" ((PCon "PAnn" (PVar "p") (PVar "ty"))) (EBinOp "++" (EApp (EVar "patNames") (EVar "p")) (EApp (EVar "tyNames") (EVar "ty"))))
(DFunDef false "patNames" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))
(DTypeSig false "recFieldNames" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recFieldNames" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patNames") (EVar "p")))
(DFunDef false "recFieldNames" (PWild) (EListLit))
(DTypeSig true "buildScopes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "FileScopes")))
(DFunDef false "buildScopes" ((PVar "decls")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EVar "decls"))) (DoLet false false (PVar "w") (EApp (EApp (EApp (EApp (EApp (EVar "W") (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EListLit)))) (DoLet false false (PVar "imports") (EApp (EApp (EVar "mintTable") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EVar "importSites")) (EVar "prog")))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "mintTable") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EVar "topSites")) (EVar "prog")))) (DoLet false false (PVar "scope") (ERecordCreate "Scope" ((fa "scRecent" (EListLit)) (fa "scOuter" (EVar "omEmpty")) (fa "scTops" (EVar "tops")) (fa "scImports" (EVar "imports"))))) (DoExpr (EApp (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "scope")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "finish") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EVar "wildPaths")) (EVar "prog"))))))
(DTypeSig false "finish" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "FileScopes"))))
(DFunDef false "finish" ((PCon "W" (PVar "bs") (PVar "us") (PVar "alts") PWild (PVar "ms")) (PVar "wild")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "reverseL") (EUnOp "!" (EVar "bs")))) (DoLet false false (PVar "uses") (EApp (EVar "reverseL") (EUnOp "!" (EVar "us")))) (DoLet false false (PVar "sites") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "counts") (EApp (EApp (EVar "arrayMake") (EApp (EMethodRef "length") (EVar "binders"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "setUseSite") (EVar "sites"))) (EVar "uses"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "setBinderSite") (EVar "sites"))) (EVar "binders"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "setAltSite") (EVar "sites"))) (EApp (EVar "reverseL") (EUnOp "!" (EVar "alts"))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "countUse") (EVar "counts"))) (EVar "uses"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "countBinder") (EVar "counts"))) (EUnOp "!" (EVar "ms")))) (DoExpr (ERecordCreate "FileScopes" ((fa "fsBinders" (EVar "binders")) (fa "fsUses" (EVar "uses")) (fa "fsWild" (EVar "wild")) (fa "fsSites" (EVar "sites")) (fa "fsCounts" (EVar "counts")))))))
(DTypeSig false "setUseSite" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder")) (TyFun (TyCon "Use") (TyCon "Unit"))))
(DFunDef false "setUseSite" ((PVar "m") (PRec "Use" ((rf "useSite" (PVar "loc")) (rf "useBinder" (PCon "Some" (PVar "b")))) true)) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "siteKey") (EVar "loc"))) (EVar "b")) (EVar "m")))
(DFunDef false "setUseSite" (PWild PWild) (ELit LUnit))
(DTypeSig false "setBinderSite" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder")) (TyFun (TyCon "Binder") (TyCon "Unit"))))
(DFunDef false "setBinderSite" ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "siteKey") (EFieldAccess (EVar "b") "binderSpan"))) (EVar "b")) (EVar "m")))
(DTypeSig false "setAltSite" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Binder")) (TyFun (TyTuple (TyCon "Loc") (TyCon "Binder")) (TyCon "Unit"))))
(DFunDef false "setAltSite" ((PVar "m") (PTuple (PVar "loc") (PVar "b"))) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "siteKey") (EVar "loc"))) (EVar "b")) (EVar "m")))
(DTypeSig false "countBinder" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Binder") (TyCon "Unit"))))
(DFunDef false "countBinder" ((PVar "m") (PVar "b")) (EApp (EApp (EVar "bump") (EVar "m")) (EFieldAccess (EVar "b") "binderId")))
(DTypeSig false "countUse" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Use") (TyCon "Unit"))))
(DFunDef false "countUse" ((PVar "m") (PRec "Use" ((rf "useBinder" (PCon "Some" (PVar "b")))) true)) (EApp (EApp (EVar "bump") (EVar "m")) (EFieldAccess (EVar "b") "binderId")))
(DFunDef false "countUse" (PWild PWild) (ELit LUnit))
(DTypeSig false "bump" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "bump" ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "arraySet") (EVar "i")) (EBinOp "+" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "arrayGet") (EVar "i")) (EVar "m"))) (ELit (LInt 1)))) (EVar "m")))
(DTypeSig false "importSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "importSites" ((PCon "DUse" PWild (PCon "UseGroup" (PVar "path") (PVar "members")) PWild)) (EApp (EApp (EMethodRef "map") (EApp (EVar "importSite") (EVar "path"))) (EVar "members")))
(DFunDef false "importSites" (PWild) (EListLit))
(DTypeSig false "importSite" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UseMember") (TyCon "Site"))))
(DFunDef false "importSite" ((PVar "path") (PCon "UseMember" (PVar "n") PWild (PVar "loc") (PVar "alias"))) (EApp (EApp (EApp (EApp (EApp (EVar "Site") (EApp (EApp (EVar "optionOr") (EVar "n")) (EVar "alias"))) (EVar "loc")) (EVar "BImport")) (EVar "path")) (EVar "n")))
(DTypeSig false "wildPaths" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildPaths" ((PCon "DUse" PWild (PCon "UseWild" (PVar "path")) PWild)) (EListLit (EVar "path")))
(DFunDef false "wildPaths" (PWild) (EListLit))
(DTypeSig false "topSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "topSites" ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "site") PWild)) (EListLit (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "site")) (EVar "BTopLevel"))))
(DFunDef false "topSites" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n")) (rf "edLoc" (PVar "l"))) true))) (EListLit (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "l")) (EVar "BTopLevel"))))
(DFunDef false "topSites" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "letBindSite") (EVar "BLetGroup"))) (EVar "binds")))
(DFunDef false "topSites" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodSite")) (EVar "methods")))
(DFunDef false "topSites" (PWild) (EListLit))
(DTypeSig false "ifaceMethodSite" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ifaceMethodSite" ((PCon "IfaceMethod" (PVar "n") PWild PWild (PVar "loc"))) (EListLit (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EApp (EApp (EVar "optionOr") (EVar "noDeclLoc")) (EVar "loc"))) (EVar "BTopLevel"))))
(DTypeSig false "plainSite" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderKind") (TyCon "Site")))))
(DFunDef false "plainSite" ((PVar "n") (PVar "loc") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "Site") (EVar "n")) (EVar "loc")) (EVar "k")) (EListLit)) (ELit (LString ""))))
(DTypeSig false "letBindSite" (TyFun (TyCon "BinderKind") (TyFun (TyCon "LetBind") (TyCon "Site"))))
(DFunDef false "letBindSite" ((PVar "k") (PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "loc")) (EVar "k")))
(DData Public "SiteKind" () ((variant "SitePlain" (ConPos)) (variant "SitePun" (ConPos)) (variant "SiteAs" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SiteKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SitePlain") (PCon "SitePlain")) () (EVar "True")) (arm (PTuple (PCon "SitePun") (PCon "SitePun")) () (EVar "True")) (arm (PTuple (PCon "SiteAs") (PCon "SiteAs")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "NameSite" () ((variant "NameSite" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "SiteKind")))) ())
(DTypeSig true "patNameSites" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "patNameSites" ((PCon "PVar" (PVar "x") (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "NameSite") (EVar "x")) (EVar "l")) (EVar "SitePlain")))))
(DFunDef false "patNameSites" ((PCon "PWild")) (EListLit))
(DFunDef false "patNameSites" ((PCon "PLit" PWild)) (EListLit))
(DFunDef false "patNameSites" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patNameSites") (EVar "a")) (EApp (EVar "patNameSites") (EVar "b"))))
(DFunDef false "patNameSites" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EBinOp "::" (EApp (EApp (EApp (EVar "NameSite") (EVar "x")) (EVar "l")) (EVar "SiteAs")) (EApp (EVar "patNameSites") (EVar "p"))))
(DFunDef false "patNameSites" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "patNameSites" ((PCon "PRng" PWild PWild PWild)) (EListLit))
(DFunDef false "patNameSites" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "recFieldNameSites")) (EVar "fields")))
(DFunDef false "patNameSites" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patNameSites") (EVar "p")))
(DTypeSig false "recFieldNameSites" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "recFieldNameSites" ((PCon "RecPatField" (PVar "name") (PVar "l") PWild (PCon "None"))) (EListLit (EApp (EApp (EApp (EVar "NameSite") (EVar "name")) (EVar "l")) (EVar "SitePun"))))
(DFunDef false "recFieldNameSites" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patNameSites") (EVar "p")))
(DTypeSig true "ownerNameSites" (TyFun (TyCon "BodyOwner") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "ownerNameSites" ((PCon "OwnerClause" PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "ownerNameSites" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "ownerNameSites" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DFunDef false "ownerNameSites" ((PCon "OwnerTest" PWild)) (EListLit))
(DFunDef false "ownerNameSites" ((PCon "OwnerProp" PWild (PVar "params"))) (EApp (EApp (EMethodRef "map") (EVar "propParamNameSite")) (EVar "params")))
(DFunDef false "ownerNameSites" ((PCon "OwnerLetGroup" PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DTypeSig false "propParamNameSite" (TyFun (TyCon "PropParam") (TyCon "NameSite")))
(DFunDef false "propParamNameSite" ((PCon "PropParam" (PVar "n") (PVar "l") PWild PWild)) (EApp (EApp (EApp (EVar "NameSite") (EVar "n")) (EVar "l")) (EVar "SitePlain")))
(DTypeSig false "binderSite" (TyFun (TyCon "BinderKind") (TyFun (TyCon "NameSite") (TyCon "Site"))))
(DFunDef false "binderSite" ((PVar "k") (PCon "NameSite" (PVar "n") (PVar "l") PWild)) (EApp (EApp (EApp (EVar "plainSite") (EVar "n")) (EVar "l")) (EVar "k")))
(DTypeSig false "patSites" (TyFun (TyCon "BinderKind") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "patSites" ((PVar "k") (PVar "p")) (EApp (EApp (EMethodRef "map") (EApp (EVar "binderSite") (EVar "k"))) (EApp (EVar "patNameSites") (EVar "p"))))
(DTypeSig false "ownerSites" (TyFun (TyCon "BodyOwner") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ownerSites" ((PVar "owner")) (EApp (EApp (EMethodRef "map") (EApp (EVar "binderSite") (EVar "BParam"))) (EApp (EVar "ownerNameSites") (EVar "owner"))))
(DTypeSig false "recentLevels" (TyCon "Int"))
(DFunDef false "recentLevels" () (ELit (LInt 8)))
(DTypeSig false "shortLevel" (TyCon "Int"))
(DFunDef false "shortLevel" () (ELit (LInt 8)))
(DTypeSig false "enter" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyCon "Scope") (TyCon "Scope")))))
(DFunDef false "enter" (PWild (PList) (PVar "scope")) (EVar "scope"))
(DFunDef false "enter" ((PVar "w") (PVar "sites") (PVar "scope")) (EIf (EApp (EApp (EVar "longerThan") (EVar "shortLevel")) (EVar "sites")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "values") (EApp (EApp (EVar "mintTable") (EVar "w")) (EVar "sites")))) (DoExpr (ERecordUpdate (EVar "scope") ((fa "scRecent" (EListLit)) (fa "scOuter" (EApp (EApp (EVar "indexLevel") (EVar "level")) (EApp (EVar "outerWithRecent") (EVar "scope")))))))) (EIf (EApp (EApp (EVar "longerThan") (EBinOp "-" (EVar "recentLevels") (ELit (LInt 1)))) (EFieldAccess (EVar "scope") "scRecent")) (ERecordUpdate (EVar "scope") ((fa "scRecent" (EListLit (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EListLit)) (EVar "sites")))) (fa "scOuter" (EApp (EVar "outerWithRecent") (EVar "scope"))))) (EIf (EVar "otherwise") (ERecordUpdate (EVar "scope") ((fa "scRecent" (EBinOp "::" (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EListLit)) (EVar "sites")) (EFieldAccess (EVar "scope") "scRecent"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "outerWithRecent" (TyFun (TyCon "Scope") (TyApp (TyCon "OrdMap") (TyCon "Binder"))))
(DFunDef false "outerWithRecent" ((PVar "scope")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "indexLevel")) (EFieldAccess (EVar "scope") "scOuter")) (EFieldAccess (EVar "scope") "scRecent")))
(DTypeSig false "indexLevel" (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Binder")) (TyApp (TyCon "OrdMap") (TyCon "Binder")))))
(DFunDef false "indexLevel" ((PVar "level") (PVar "outer")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "binderName")) (EVar "b")) (EVar "m")))) (EVar "outer")) (EVar "level")))
(DTypeSig false "mintTable" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder")))))
(DFunDef false "mintTable" ((PVar "w") (PVar "sites")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "mintInto") (EVar "w")) (EMethodRef "index"))) (EVar "sites"))) (DoExpr (EMethodRef "index"))))
(DTypeSig false "mintInto" (TyFun (TyCon "W") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Binder")) (TyFun (TyCon "Site") (TyCon "Unit")))))
(DFunDef false "mintInto" ((PVar "w") (PVar "index") (PCon "Site" (PVar "n") (PVar "l") (PVar "k") (PVar "from") (PVar "origin"))) (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EMethodRef "index")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EVar "pushAlt") (EVar "w")) (EVar "l")) (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mintOne") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "k")) (EVar "from")) (EVar "origin"))) (EMethodRef "index")))))
(DTypeSig false "mintLevel" (TyFun (TyCon "W") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Binder"))))))
(DFunDef false "mintLevel" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "mintLevel" ((PVar "w") (PVar "acc") (PCons (PCon "Site" (PVar "n") (PVar "l") (PVar "k") (PVar "from") (PVar "origin")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "findBinder") (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushAlt") (EVar "w")) (EVar "l")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EVar "acc")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mintLevel") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mintOne") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "k")) (EVar "from")) (EVar "origin")) (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "pushAlt" (TyFun (TyCon "W") (TyFun (TyCon "Loc") (TyFun (TyCon "Binder") (TyCon "Unit")))))
(DFunDef false "pushAlt" ((PCon "W" PWild PWild (PVar "alts") PWild PWild) (PVar "l") (PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "alts")) (EBinOp "::" (ETuple (EVar "l") (EVar "b")) (EUnOp "!" (EVar "alts")))))
(DTypeSig false "mintOne" (TyFun (TyCon "W") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderKind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Binder"))))))))
(DFunDef false "mintOne" ((PCon "W" (PVar "bs") PWild PWild (PVar "counter") PWild) (PVar "n") (PVar "l") (PVar "k") (PVar "from") (PVar "origin")) (EBlock (DoLet false false (PVar "id") (EUnOp "!" (EVar "counter"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EVar "id") (ELit (LInt 1))))) (DoLet false false (PVar "b") (ERecordCreate "Binder" ((fa "binderName" (EVar "n")) (fa "binderKind" (EVar "k")) (fa "binderSpan" (EVar "l")) (fa "binderId" (EVar "id")) (fa "binderFrom" (EVar "from")) (fa "binderOrigin" (EVar "origin"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bs")) (EBinOp "::" (EVar "b") (EUnOp "!" (EVar "bs"))))) (DoExpr (EVar "b"))))
(DTypeSig false "findBinder" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "findBinder" ((PVar "n")) (EApp (EDictApp "find") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderName") (EVar "n")))))
(DTypeSig false "lookupScope" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "lookupScope" ((PVar "n") (PVar "scope")) (ELetGroup ((lgb "lookupRecent" (clause ((PCons (PVar "level") (PVar "rest"))) (EMatch (EApp (EApp (EVar "findBinder") (EVar "n")) (EVar "level")) (arm (PCon "None") () (EApp (EVar "lookupRecent") (EVar "rest"))) (arm (PVar "found") () (EVar "found")))) (clause ((PList)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scOuter")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "scTops")) (arm (PCon "None") () (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "scImports"))) (arm (PVar "found") () (EVar "found")))) (arm (PVar "found") () (EVar "found")))))) (EApp (EVar "lookupRecent") (EFieldAccess (EVar "scope") "scRecent"))))
(DTypeSig false "noteUse" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "noteUse" ((PCon "W" PWild (PVar "us") PWild PWild PWild) (PVar "scope") (PVar "loc") (PVar "n")) (EApp (EApp (EVar "$setRef") (EVar "us")) (EBinOp "::" (ERecordCreate "Use" ((fa "useName" (EVar "n")) (fa "useSite" (EVar "loc")) (fa "useBinder" (EApp (EApp (EVar "lookupScope") (EVar "n")) (EVar "scope"))))) (EUnOp "!" (EVar "us")))))
(DTypeSig false "walkDecls" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "walkDecls" ((PVar "w") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "declNames") (EVar "d")))) (DoExpr (EApp (EApp (EApp (EVar "walkBodies") (EVar "w")) (EVar "scope")) (EApp (EVar "declBodies") (EVar "d")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkBodies" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyCon "Unit")))))
(DFunDef false "walkBodies" ((PVar "w") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "ownerNames") (EVar "owner")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EVar "ownerSites") (EVar "owner"))) (EVar "scope"))) (EVar "noDeclLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkExpr" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "l")) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "l")) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EVar" (PVar "n"))) (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "n")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patSites") (EVar "BLambda"))) (EVar "ps"))) (EVar "scope"))) (EVar "loc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "p") (PVar "rhs") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BLet")) (EVar "p"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "letRhsScope") (EVar "isRec")) (EVar "inner")) (EVar "scope"))) (EVar "loc")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "inner")) (EVar "loc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "scope1") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EMethodRef "map") (EApp (EVar "letBindSite") (EVar "BWhere"))) (EVar "binds"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "scope1")) (EVar "loc")) (EApp (EApp (EDictApp "flatMap") (EVar "letBindClauses")) (EVar "binds")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "loc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "arms")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "walkGuardArms") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "arms")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "leafNames") (EVar "e")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DTypeSig false "letRhsScope" (TyFun (TyCon "Bool") (TyFun (TyCon "Scope") (TyFun (TyCon "Scope") (TyCon "Scope")))))
(DFunDef false "letRhsScope" ((PVar "isRec") (PVar "inner") (PVar "scope")) (EIf (EVar "isRec") (EVar "inner") (EVar "scope")))
(DTypeSig false "letBindClauses" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "FunClause"))))
(DFunDef false "letBindClauses" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EVar "clauses"))
(DTypeSig false "walkEach" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Unit"))))))
(DFunDef false "walkEach" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "e") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkClauses" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "ps") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EApp (EDictApp "flatMap") (EVar "patNames")) (EVar "ps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patSites") (EVar "BParam"))) (EVar "ps"))) (EVar "scope"))) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkArms" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit"))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoLet false false (PVar "scope1") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BMatchArm")) (EVar "p"))) (EVar "scope"))) (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope1")) (EVar "loc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuardArms" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Unit"))))))
(DFunDef false "walkGuardArms" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuards" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Scope"))))))
(DFunDef false "walkGuards" ((PVar "w") (PVar "scope0") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BMatchArm")) (EVar "p"))) (EVar "scope"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit"))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "scope0") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "scope") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BDoBind")) (EVar "p"))) (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteMentions") (EVar "w")) (EVar "scope")) (EApp (EVar "patNames") (EVar "p")))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "enter") (EVar "w")) (EApp (EApp (EVar "patSites") (EVar "BLet")) (EVar "p"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EApp (EApp (EApp (EVar "letRhsScope") (EVar "isRec")) (EVar "inner")) (EVar "scope"))) (EVar "loc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "inner")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walkAssign") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "walkAssign" (TyFun (TyCon "W") (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))))
(DFunDef false "walkAssign" ((PVar "w") (PVar "scope") (PVar "loc") (PVar "x") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "loc")) (EVar "e")))))
