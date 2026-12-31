# META
source_lines=356
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_decl_walk.mdk — the uses in declarations: signatures, bodies,
-- `impl` heads, `deriving` entries and import members.

import frontend.ast.{
  implIfaceLoc, Loc, Ty(..), UseMember, UsePath(..), useMemberLoc,
  useMemberOrigin, useMemberLocal, PropParam(..), MethodDefault(..),
  IfaceMethod(..), ImplMethod(..), Field(..), ConPayload(..), Variant(..),
  Decl(..), ExternDecl(..), Require, DeriveRef(..), KindAnn, Attr(..)
}
import frontend.parser.{DeclPos, declPosLine, declPosEndLine}
import list.{findMap}
import support.util.{splitLast}
import tools.refindex_context.{bump, hmGetC, hmSetC, originFor}
import tools.refindex_data.{ImplSite(..)}
import tools.refindex_keys.{
  nsVal, nsTy, nsCtor, nsMethod, nsEffect, mkKey, extKey, ifaceTyKey, joinDotL
}
import tools.refindex_record.{
  Walk(..), recordDef, recordRef, recordInert, pushRow, pushOcc, resolveIn,
  resolveIface, ifaceModId, recordIfaceMention, mkNamedFrame, locWithUriOf
}
import tools.refindex_sites.{
  withUri, patBinders, endToken, headToken, lastSegment, ppNameLoc, bareDecl,
  nameLocOf, childLocsOf, childLocOr
}
import tools.refindex_walk.{
  walkExpr, walkBinds, walkClauses, walkPat, walkTy, walkTyParams, walkTys
}

export
walkDecls : Walk -> List (Decl, DeclPos) -> Unit
walkDecls _ [] = ()
walkDecls w ((d, p) :: rest) =
  let loc = nameLocOf w.uri p
  openSpan w p
  recordImplHeads w d loc p
  recordSigName w d loc
  recordAlias w d
  walkDeclBody w d loc
  walkDecls w rest

openSpan : Walk -> DeclPos -> Unit
openSpan w p =
  let ctx = w.ctx
  let lines = (declPosLine p, declPosEndLine p)
  ctx.span := lines
  pushRow ctx ctx.spans w.uri lines

recordAlias : Walk -> Decl -> Unit
recordAlias w d = match bareDecl d
  DTypeAlias { tyAliasName, tyAliasRhs, ... } => match headTypeKey w tyAliasRhs
    Some key => hmSetC w.ctx w.ctx.aliases (mkKey w.me nsTy tyAliasName) key
    None => ()
  _ => ()

-- `walkDecls` over a library module: what it declares and which instances it gives,
-- not what its bodies use.
export
walkSurface : Walk -> List (Decl, DeclPos) -> Unit
walkSurface _ [] = ()
walkSurface w ((d, p) :: rest) =
  let loc = nameLocOf w.uri p
  openSpan w p
  recordImplHeads w d loc p
  recordSigName w d loc
  recordAlias w d
  recordInstances w loc d
  walkSurface w rest

-- A value signature's name token is a definition site of the binding it types, as the
-- heads of its clauses are: a rename that left it would leave the renamed binding with no
-- signature.
recordSigName : Walk -> Decl -> Loc -> Unit
recordSigName w decl0 loc = go decl0
  where
    go (DTypeSig _ n _ _) = recordDef w.ctx (mkKey w.me nsVal n) w.uri loc
    go (DAttrib _ inner) = go inner
    go _ = ()

-- The heads of an `impl`'s method clauses are definition sites of the interface's method,
-- under its key: a rename of the method edits them, and its uses include them.  The key is
-- found by the interface the header names (`ifaceModId`).  This is done in the walk and not
-- with the module's own declarations, since the interface may be imported.
recordImplHeads : Walk -> Decl -> Loc -> DeclPos -> Unit
recordImplHeads w x0 loc p = go x0
  where
    go (DAttrib _ inner) = go inner
    go (DImpl { iface, implSource, tys, methods, ... }) =
      let locs = childLocsOf w.uri p
      implHeadsGo w (ifaceModId w iface) loc methods locs
      pushInstance
        w
        False
        iface
        (childLocOr loc (map (locWithUriOf w) (implIfaceLoc implSource)))
        (filterMap (headTypeKey w) tys)
        (methodHeads methods locs)
    go _ = ()

    methodHeads [] _ = []
    methodHeads ((ImplMethod n _ _) :: ms) [] = (n, loc) :: methodHeads ms []
    methodHeads ((ImplMethod n _ _) :: ms) (l :: ls) =
      (n, childLocOr loc l) :: methodHeads ms ls

pushInstance : Walk ->
  Bool ->
  String ->
  Loc ->
  List String ->
  List (String, Loc) ->
  Unit
pushInstance w derived iface loc types methods =
  let ctx = w.ctx
  let (first, last) = !ctx.span
  bump ctx
  ctx.impls :=
    ImplSite {
        isIface = ifaceTyKey (resolveIface w iface),
        isTypes = types,
        isUri = w.uri,
        isLoc = loc,
        isMethods = methods,
        isDerived = derived,
        isFirst = first,
        isLast = last,
      }
      :: !ctx.impls

-- the key of the type constructor at the head of [ty], when it has one.
headTypeKey : Walk -> Ty -> Option String
headTypeKey w (TyCon { tyConName = name }) = Some (resolveIn w nsTy name)
headTypeKey w (TyApp f _) = headTypeKey w f
headTypeKey w (TyQual t _ _) = headTypeKey w t
headTypeKey _ _ = None

-- The interface uses in a declaration's head: `impl I T`, and each `deriving` entry
-- with the instance it stands for.
recordInstances : Walk -> Loc -> Decl -> Unit
recordInstances w loc decl = match bareDecl decl
  DImpl { iface, implSource, tys, ... } =>
    recordImplIfaceUse w iface (implIfaceLoc implSource)
    walkTys w loc tys
  DData { dataName, dataDerives, ... } =>
    each (recordDerive w dataName) dataDerives
  DNewtype { newtypeName, newtypeDerives, ... } =>
    each (recordDerive w newtypeName) newtypeDerives
  _ => ()

recordDerive : Walk -> String -> DeriveRef -> Unit
recordDerive w _ (DeriveRef iface None) = recordIfaceMention w iface
recordDerive w tyName (DeriveRef iface (Some l)) =
  let loc = endToken (lastSegment iface) (locWithUriOf w l)
  recordRef w.ctx (ifaceTyKey (resolveIface w iface)) w.uri loc
  pushInstance w True iface loc [resolveIn w nsTy tyName] []

-- An `ImplMethod` is one clause, and the parser gives one place a clause, in the same
-- order.  A clause it gives none has the place of the declaration.
implHeadsGo : Walk ->
  String ->
  Loc ->
  List ImplMethod ->
  List (Option Loc) ->
  Unit
implHeadsGo w ifaceMid loc xs0 xs1 = go xs0 xs1
  where
    go [] _ = ()
    go ((ImplMethod n _ _) :: rest) [] =
      recordImplHead w ifaceMid n loc
      go rest []
    go ((ImplMethod n _ _) :: rest) (c :: cs) =
      recordImplHead w ifaceMid n (childLocOr loc c)
      go rest cs

-- The interface's name in an `impl` header is a use of it, under the key its declaration
-- has, which is of `nsTy` (see `nsIface`).  A derived instance has no such token.
recordImplIfaceUse : Walk -> String -> Option Loc -> Unit
recordImplIfaceUse _ _ None = ()
recordImplIfaceUse w iface (Some l) =
  recordRef
    w.ctx
    (ifaceTyKey (resolveIface w iface))
    w.uri
    (endToken (lastSegment iface) (locWithUriOf w l))

recordImplHead : Walk -> String -> String -> Loc -> Unit
recordImplHead w ifaceMid n loc =
  recordDef w.ctx (mkKey ifaceMid nsMethod n) w.uri loc

walkDeclBody : Walk -> Decl -> Loc -> Unit
walkDeclBody w x0 loc = go x0
  where
    go (DFunDef _ _ pats body _ _) =
      each (walkPat w loc) pats
      let frame = mkNamedFrame w (flatMap (patBinders loc) pats)
      walkExpr w [frame] loc body
    go (DTypeSig _ _ ty _) = walkTy w loc ty
    go (DExtern (ExternDecl { edTy = ty, edBinds, ... })) =
      walkTy w loc ty
      each (b => each (recordInert w) ["bind", b.ebHost]) edBinds
    go (d@(DData { dataParams, dataParamKinds, dataCtors = variants, dataCtorBinders, ... })) =
      walkTyParams w dataParams dataParamKinds
      each (walkCtorBinders w) dataCtorBinders
      walkVariants w loc variants
      recordInstances w loc d
    go (d@(DNewtype { newtypeParams, newtypeParamKinds, newtypeCtorBinders, newtypeFieldTy = fieldTy, ... })) =
      walkTyParams w newtypeParams newtypeParamKinds
      walkCtorBinders w newtypeCtorBinders
      walkTy w loc fieldTy
      recordInstances w loc d
    go (DTypeAlias { tyAliasParams, tyAliasParamKinds, tyAliasRhs = rhs, ... }) =
      walkTyParams w tyAliasParams tyAliasParamKinds
      walkTy w loc rhs
    go (DEffect _ _ domain axes _ _) =
      each (recordInert w) (toList domain)
      each
        ((axis, kind) =>
          recordInert w axis
          recordInert w kind)
        axes
    go (DUse _ path useLoc) = walkImport w (withUri w.uri useLoc) path
    go (DInterface { typarams, typaramKinds, supers, methods, ... }) =
      walkTyParams w typarams typaramKinds
      each
        (s =>
          recordIfaceMention w s.superHead
          each (recordInert w) s.superParams)
        supers
      walkIfaceMethods w loc methods
    go (d@(DImpl { reqs, methods, ... })) =
      recordInstances w loc d
      each (walkRequire w loc) reqs
      walkImplMethods w loc methods
    go (DProp _ _ params _ body) =
      each ((PropParam _ _ _ ty) => walkTy w loc ty) params
      let frame = mkNamedFrame w (map ppNameLoc params)
      walkExpr w [frame] loc body
    go (DTest _ _ _ body) = walkExpr w [] loc body
    go (DLetGroup _ binds) = walkBinds w [] loc binds
    go (DAttrib attrs inner) =
      each (attributeName >> recordInert w) attrs
      go inner

attributeName : Attr -> String
attributeName (AttrDeprecated _) = "deprecated"
attributeName AttrInline = "inline"
attributeName AttrMustUse = "must_use"
attributeName AttrNoInline = "noinline"

walkCtorBinders : Walk -> List (String, KindAnn) -> Unit
walkCtorBinders w binders =
  walkTyParams w (map fst binders) (map (b => Some (snd b)) binders)

walkRequire : Walk -> Loc -> Require -> Unit
walkRequire w loc r =
  recordIfaceMention w r.requireHead
  walkTys w loc r.requireArgs

walkVariants : Walk -> Loc -> List Variant -> Unit
walkVariants w loc xs0 = go xs0
  where
    go [] = ()
    go ((Variant _ payload) :: rest) =
      walkPayload w loc payload
      go rest

walkPayload : Walk -> Loc -> ConPayload -> Unit
walkPayload w loc (ConPos tys) = walkTys w loc tys
walkPayload w loc (ConNamed fields _) = walkFieldTys w loc fields

walkFieldTys : Walk -> Loc -> List Field -> Unit
walkFieldTys w loc xs0 = go xs0
  where
    go [] = ()
    go ((Field _ ty) :: rest) =
      walkTy w loc ty
      go rest

walkIfaceMethods : Walk -> Loc -> List IfaceMethod -> Unit
walkIfaceMethods w loc xs0 = go xs0
  where
    go [] = ()
    go ((IfaceMethod _ ty mdef _) :: rest) =
      walkTy w loc ty
      walkMethodDefault w loc mdef
      go rest

walkMethodDefault : Walk -> Loc -> Option MethodDefault -> Unit
walkMethodDefault _ _ None = ()
walkMethodDefault w loc (Some (MethodDefault clauses)) =
  walkClauses w [] loc clauses

walkImplMethods : Walk -> Loc -> List ImplMethod -> Unit
walkImplMethods w loc xs0 = go xs0
  where
    go [] = ()
    go ((ImplMethod _ pats body) :: rest) =
      each (walkPat w loc) pats
      let frame = mkNamedFrame w (flatMap (patBinders loc) pats)
      walkExpr w [frame] loc body
      go rest

-- The names an import is written with.  A member names a declaration, so its token
-- answers a position, and it is kept apart from the uses; the alias `g` of `f as g` is
-- answered by `f`'s declaration too.
walkImport : Walk -> Loc -> UsePath -> Unit
walkImport _ _ (UseName [] | UseName [_]) = ()
walkImport w loc (UseName ns) = match splitLast ns
  Some (pre, nm) => recordImported w (joinDotL pre) nm (endToken nm loc)
  None => ()
walkImport w _ (UseGroup srcPath members) =
  each (recordImportMember w (joinDotL srcPath)) members
walkImport _ _ (UseWild _) = ()
walkImport w _ (UseAlias _ alias) = recordInert w alias

recordImportMember : Walk -> String -> UseMember -> Unit
recordImportMember w srcMod m =
  let name = useMemberOrigin m
  let alias = useMemberLocal m
  let written = locWithUriOf w (useMemberLoc m)
  recordImported w srcMod name (headToken name written)
  match memberKey w srcMod name
    Some key if alias /= name =>
      let ctx = w.ctx
      pushOcc ctx w.uri (endToken alias written) key
      hmSetC
        ctx
        ctx.renames
        key
        (alias :: optionOr [] (hmGetC ctx ctx.renames key))
    _ => ()

-- One imported name, at its token.
recordImported : Walk -> String -> String -> Loc -> Unit
recordImported w srcMod name site =
  let ctx = w.ctx
  let key = match memberKey w srcMod name
    None => extKey nsVal name
    Some known => known
  pushOcc ctx w.uri site key
  pushRow ctx ctx.imports key (w.uri, site)

memberKey : Walk -> String -> String -> Option String
memberKey w srcMod name =
  findMap (ns => originFor w.ctx w.me srcMod ns name) importMemberNamespaces

-- `nsIface` is left out: an interface is also in `nsTy`, the key its uses carry.
importMemberNamespaces : List String
importMemberNamespaces = [nsTy, nsVal, nsMethod, nsCtor, nsEffect]

-- A doctest's expression is code of its module's scope: the names in it are uses.
export
walkExample : Walk -> (Decl, DeclPos) -> Unit
walkExample w (d, p) =
  let ctx = w.ctx
  ctx.span := (declPosLine p, declPosEndLine p)
  walkDeclBody w d (nameLocOf w.uri p)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "implIfaceLoc" false) (mem "Loc" false) (mem "Ty" true) (mem "UseMember" false) (mem "UsePath" true) (mem "useMemberLoc" false) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Require" false) (mem "DeriveRef" true) (mem "KindAnn" false) (mem "Attr" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "bump" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "originFor" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "ImplSite" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsMethod" false) (mem "nsEffect" false) (mem "mkKey" false) (mem "extKey" false) (mem "ifaceTyKey" false) (mem "joinDotL" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "Walk" true) (mem "recordDef" false) (mem "recordRef" false) (mem "recordInert" false) (mem "pushRow" false) (mem "pushOcc" false) (mem "resolveIn" false) (mem "resolveIface" false) (mem "ifaceModId" false) (mem "recordIfaceMention" false) (mem "mkNamedFrame" false) (mem "locWithUriOf" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "withUri" false) (mem "patBinders" false) (mem "endToken" false) (mem "headToken" false) (mem "lastSegment" false) (mem "ppNameLoc" false) (mem "bareDecl" false) (mem "nameLocOf" false) (mem "childLocsOf" false) (mem "childLocOr" false))))
(DUse false (UseGroup ("tools" "refindex_walk") ((mem "walkExpr" false) (mem "walkBinds" false) (mem "walkClauses" false) (mem "walkPat" false) (mem "walkTy" false) (mem "walkTyParams" false) (mem "walkTys" false))))
(DTypeSig true "walkDecls" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkDecls" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkDecls" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "rest")))))
(DTypeSig false "openSpan" (TyFun (TyCon "Walk") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))
(DFunDef false "openSpan" ((PVar "w") (PVar "p")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoLet false false (PVar "lines") (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "spans")) (EFieldAccess (EVar "w") "uri")) (EVar "lines")))))
(DTypeSig false "recordAlias" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "recordAlias" ((PVar "w") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None) (rf "tyAliasRhs" None)) true) () (EMatch (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "tyAliasRhs")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EFieldAccess (EVar "w") "ctx") "aliases")) (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "w") "me")) (EVar "nsTy")) (EVar "tyAliasName"))) (EVar "key"))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig true "walkSurface" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkSurface" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkSurface" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "rest")))))
(DTypeSig false "recordSigName" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordSigName" ((PVar "w") (PVar "decl0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "recordDef") (EFieldAccess (EVar "w") "ctx")) (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "w") "me")) (EVar "nsVal")) (EVar "n"))) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "recordImplHeads" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))))
(DFunDef false "recordImplHeads" ((PVar "w") (PVar "x0") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "childLocsOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "implHeadsGo") (EVar "w")) (EApp (EApp (EVar "ifaceModId") (EVar "w")) (EVar "iface"))) (EVar "loc")) (EVar "methods")) (EVar "locs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "False")) (EVar "iface")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EApp (EApp (EVar "map") (EApp (EVar "locWithUriOf") (EVar "w"))) (EApp (EVar "implIfaceLoc") (EVar "implSource"))))) (EApp (EApp (EVar "filterMap") (EApp (EVar "headTypeKey") (EVar "w"))) (EVar "tys"))) (EApp (EApp (EVar "methodHeads") (EVar "methods")) (EVar "locs")))))) (clause (PWild) (ELit LUnit))) (lgb "methodHeads" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PList)) (EBinOp "::" (ETuple (EVar "n") (EVar "loc")) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EListLit)))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "l"))) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EVar "ls")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "pushInstance" (TyFun (TyCon "Walk") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "Unit"))))))))
(DFunDef false "pushInstance" ((PVar "w") (PVar "derived") (PVar "iface") (PVar "loc") (PVar "types") (PVar "methods")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EVar "ctx") "span"))) (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "impls")) (EBinOp "::" (ERecordCreate "ImplSite" ((fa "isIface" (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (fa "isTypes" (EVar "types")) (fa "isUri" (EFieldAccess (EVar "w") "uri")) (fa "isLoc" (EVar "loc")) (fa "isMethods" (EVar "methods")) (fa "isDerived" (EVar "derived")) (fa "isFirst" (EVar "first")) (fa "isLast" (EVar "last")))) (EUnOp "!" (EFieldAccess (EVar "ctx") "impls")))))))
(DTypeSig false "headTypeKey" (TyFun (TyCon "Walk") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "headTypeKey" ((PVar "w") (PRec "TyCon" ((rf "tyConName" (PVar "name"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyApp" (PVar "f") PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "f")))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "t")))
(DFunDef false "headTypeKey" (PWild PWild) (EVar "None"))
(DTypeSig false "recordInstances" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "recordInstances" ((PVar "w") (PVar "loc") (PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None)) true) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordImplIfaceUse") (EVar "w")) (EVar "iface")) (EApp (EVar "implIfaceLoc") (EVar "implSource")))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys"))))) (arm (PRec "DData" ((rf "dataName" None) (rf "dataDerives" None)) true) () (EApp (EApp (EVar "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "dataName"))) (EVar "dataDerives"))) (arm (PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeDerives" None)) true) () (EApp (EApp (EVar "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "newtypeName"))) (EVar "newtypeDerives"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "recordDerive" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "DeriveRef") (TyCon "Unit")))))
(DFunDef false "recordDerive" ((PVar "w") PWild (PCon "DeriveRef" (PVar "iface") (PCon "None"))) (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EVar "iface")))
(DFunDef false "recordDerive" ((PVar "w") (PVar "tyName") (PCon "DeriveRef" (PVar "iface") (PCon "Some" (PVar "l")))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "True")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "tyName")))) (EListLit)))))
(DTypeSig false "implHeadsGo" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit")))))))
(DFunDef false "implHeadsGo" ((PVar "w") (PVar "ifaceMid") (PVar "loc") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PList)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EListLit))))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PCons (PVar "c") (PVar "cs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "c")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "cs"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "recordImplIfaceUse" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "recordImplIfaceUse" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "recordImplIfaceUse" ((PVar "w") (PVar "iface") (PCon "Some" (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))))
(DTypeSig false "recordImplHead" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImplHead" ((PVar "w") (PVar "ifaceMid") (PVar "n") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "recordDef") (EFieldAccess (EVar "w") "ctx")) (EApp (EApp (EApp (EVar "mkKey") (EVar "ifaceMid")) (EVar "nsMethod")) (EVar "n"))) (EFieldAccess (EVar "w") "uri")) (EVar "loc")))
(DTypeSig false "walkDeclBody" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "walkDeclBody" ((PVar "w") (PVar "x0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild (PVar "pats") (PVar "body") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTypeSig" PWild PWild (PVar "ty") PWild)) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty")) (rf "edBinds" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "b")) (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EListLit (ELit (LString "bind")) (EFieldAccess (EVar "b") "ebHost"))))) (EVar "edBinds"))))) (clause ((PAs "d" (PRec "DData" ((rf "dataParams" None) (rf "dataParamKinds" None) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "dataParams")) (EVar "dataParamKinds"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkCtorBinders") (EVar "w"))) (EVar "dataCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkVariants") (EVar "w")) (EVar "loc")) (EVar "variants"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeParams" None) (rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" (PVar "fieldTy"))) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "newtypeParams")) (EVar "newtypeParamKinds"))) (DoExpr (EApp (EApp (EVar "walkCtorBinders") (EVar "w")) (EVar "newtypeCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "fieldTy"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasParams" None) (rf "tyAliasParamKinds" None) (rf "tyAliasRhs" (PVar "rhs"))) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "tyAliasParams")) (EVar "tyAliasParamKinds"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "rhs"))))) (clause ((PCon "DEffect" PWild PWild (PVar "domain") (PVar "axes") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EApp (EVar "toList") (EVar "domain")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "axis") (PVar "kind"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "kind")))))) (EVar "axes"))))) (clause ((PCon "DUse" PWild (PVar "path") (PVar "useLoc"))) (EApp (EApp (EApp (EVar "walkImport") (EVar "w")) (EApp (EApp (EVar "withUri") (EFieldAccess (EVar "w") "uri")) (EVar "useLoc"))) (EVar "path"))) (clause ((PRec "DInterface" ((rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "typarams")) (EVar "typaramKinds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "s") "superHead"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EFieldAccess (EVar "s") "superParams")))))) (EVar "supers"))) (DoExpr (EApp (EApp (EApp (EVar "walkIfaceMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PAs "d" (PRec "DImpl" ((rf "reqs" None) (rf "methods" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkRequire") (EVar "w")) (EVar "loc"))) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EVar "walkImplMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "PropParam" PWild PWild PWild (PVar "ty"))) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty")))) (EVar "params"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "map") (EVar "ppNameLoc")) (EVar "params")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "body"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "binds"))) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EBinOp ">>" (EVar "attributeName") (EApp (EVar "recordInert") (EVar "w")))) (EVar "attrs"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "attributeName" (TyFun (TyCon "Attr") (TyCon "String")))
(DFunDef false "attributeName" ((PCon "AttrDeprecated" PWild)) (ELit (LString "deprecated")))
(DFunDef false "attributeName" ((PCon "AttrInline")) (ELit (LString "inline")))
(DFunDef false "attributeName" ((PCon "AttrMustUse")) (ELit (LString "must_use")))
(DFunDef false "attributeName" ((PCon "AttrNoInline")) (ELit (LString "noinline")))
(DTypeSig false "walkCtorBinders" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Unit"))))
(DFunDef false "walkCtorBinders" ((PVar "w") (PVar "binders")) (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "binders"))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))) (EVar "binders"))))
(DTypeSig false "walkRequire" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Require") (TyCon "Unit")))))
(DFunDef false "walkRequire" ((PVar "w") (PVar "loc") (PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "r") "requireHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EFieldAccess (EVar "r") "requireArgs")))))
(DTypeSig false "walkVariants" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Unit")))))
(DFunDef false "walkVariants" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Variant" PWild (PVar "payload")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPayload") (EVar "w")) (EVar "loc")) (EVar "payload"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkPayload" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "ConPayload") (TyCon "Unit")))))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConPos" (PVar "tys"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys")))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "walkFieldTys") (EVar "w")) (EVar "loc")) (EVar "fields")))
(DTypeSig false "walkFieldTys" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Unit")))))
(DFunDef false "walkFieldTys" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Field" PWild (PVar "ty")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkIfaceMethods" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))
(DFunDef false "walkIfaceMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "IfaceMethod" PWild (PVar "ty") (PVar "mdef") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "walkMethodDefault") (EVar "w")) (EVar "loc")) (EVar "mdef"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkMethodDefault" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyCon "Unit")))))
(DFunDef false "walkMethodDefault" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "walkMethodDefault" ((PVar "w") (PVar "loc") (PCon "Some" (PCon "MethodDefault" (PVar "clauses")))) (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "clauses")))
(DTypeSig false "walkImplMethods" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Unit")))))
(DFunDef false "walkImplMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" PWild (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkImport" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "UsePath") (TyCon "Unit")))))
(DFunDef false "walkImport" (PWild PWild (POr (PCon "UseName" (PList)) (PCon "UseName" (PList PWild)))) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") (PVar "loc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLast") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EApp (EApp (EVar "endToken") (EVar "nm")) (EVar "loc")))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EVar "each") (EApp (EApp (EVar "recordImportMember") (EVar "w")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "walkImport" (PWild PWild (PCon "UseWild" PWild)) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseAlias" PWild (PVar "alias"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "alias")))
(DTypeSig false "recordImportMember" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "Unit")))))
(DFunDef false "recordImportMember" ((PVar "w") (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PVar "alias") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EApp (EVar "useMemberLoc") (EVar "m")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EVar "srcMod")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "/=" (EVar "alias") (EVar "name")))) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "endToken") (EVar "alias")) (EVar "written"))) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")) (EBinOp "::" (EVar "alias") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")))))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "recordImported" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImported" ((PVar "w") (PVar "srcMod") (PVar "name") (PVar "site")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoLet false false (PVar "key") (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "name"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EFieldAccess (EVar "w") "uri")) (EVar "site")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "imports")) (EVar "key")) (ETuple (EFieldAccess (EVar "w") "uri") (EVar "site"))))))
(DTypeSig false "memberKey" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "memberKey" ((PVar "w") (PVar "srcMod") (PVar "name")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "me")) (EVar "srcMod")) (EVar "ns")) (EVar "name")))) (EVar "importMemberNamespaces")))
(DTypeSig false "importMemberNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "importMemberNamespaces" () (EListLit (EVar "nsTy") (EVar "nsVal") (EVar "nsMethod") (EVar "nsCtor") (EVar "nsEffect")))
(DTypeSig true "walkExample" (TyFun (TyCon "Walk") (TyFun (TyTuple (TyCon "Decl") (TyCon "DeclPos")) (TyCon "Unit"))))
(DFunDef false "walkExample" ((PVar "w") (PTuple (PVar "d") (PVar "p"))) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p"))))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EApp (EApp (EVar "nameLocOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "implIfaceLoc" false) (mem "Loc" false) (mem "Ty" true) (mem "UseMember" false) (mem "UsePath" true) (mem "useMemberLoc" false) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Require" false) (mem "DeriveRef" true) (mem "KindAnn" false) (mem "Attr" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "bump" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "originFor" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "ImplSite" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsMethod" false) (mem "nsEffect" false) (mem "mkKey" false) (mem "extKey" false) (mem "ifaceTyKey" false) (mem "joinDotL" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "Walk" true) (mem "recordDef" false) (mem "recordRef" false) (mem "recordInert" false) (mem "pushRow" false) (mem "pushOcc" false) (mem "resolveIn" false) (mem "resolveIface" false) (mem "ifaceModId" false) (mem "recordIfaceMention" false) (mem "mkNamedFrame" false) (mem "locWithUriOf" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "withUri" false) (mem "patBinders" false) (mem "endToken" false) (mem "headToken" false) (mem "lastSegment" false) (mem "ppNameLoc" false) (mem "bareDecl" false) (mem "nameLocOf" false) (mem "childLocsOf" false) (mem "childLocOr" false))))
(DUse false (UseGroup ("tools" "refindex_walk") ((mem "walkExpr" false) (mem "walkBinds" false) (mem "walkClauses" false) (mem "walkPat" false) (mem "walkTy" false) (mem "walkTyParams" false) (mem "walkTys" false))))
(DTypeSig true "walkDecls" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkDecls" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkDecls" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "rest")))))
(DTypeSig false "openSpan" (TyFun (TyCon "Walk") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))
(DFunDef false "openSpan" ((PVar "w") (PVar "p")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoLet false false (PVar "lines") (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "spans")) (EFieldAccess (EVar "w") "uri")) (EVar "lines")))))
(DTypeSig false "recordAlias" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "recordAlias" ((PVar "w") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None) (rf "tyAliasRhs" None)) true) () (EMatch (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "tyAliasRhs")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EFieldAccess (EVar "w") "ctx") "aliases")) (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "w") "me")) (EVar "nsTy")) (EVar "tyAliasName"))) (EVar "key"))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig true "walkSurface" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit"))))
(DFunDef false "walkSurface" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkSurface" ((PVar "w") (PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "openSpan") (EVar "w")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHeads") (EVar "w")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "recordSigName") (EVar "w")) (EVar "d")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "recordAlias") (EVar "w")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "rest")))))
(DTypeSig false "recordSigName" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordSigName" ((PVar "w") (PVar "decl0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "recordDef") (EFieldAccess (EVar "w") "ctx")) (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "w") "me")) (EVar "nsVal")) (EVar "n"))) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "recordImplHeads" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyCon "Unit"))))))
(DFunDef false "recordImplHeads" ((PVar "w") (PVar "x0") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "childLocsOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "implHeadsGo") (EVar "w")) (EApp (EApp (EVar "ifaceModId") (EVar "w")) (EVar "iface"))) (EVar "loc")) (EVar "methods")) (EVar "locs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "False")) (EVar "iface")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EApp (EApp (EMethodRef "map") (EApp (EVar "locWithUriOf") (EVar "w"))) (EApp (EVar "implIfaceLoc") (EVar "implSource"))))) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "headTypeKey") (EVar "w"))) (EVar "tys"))) (EApp (EApp (EVar "methodHeads") (EVar "methods")) (EVar "locs")))))) (clause (PWild) (ELit LUnit))) (lgb "methodHeads" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PList)) (EBinOp "::" (ETuple (EVar "n") (EVar "loc")) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EListLit)))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "ms")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "l"))) (EApp (EApp (EVar "methodHeads") (EVar "ms")) (EVar "ls")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "pushInstance" (TyFun (TyCon "Walk") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "Unit"))))))))
(DFunDef false "pushInstance" ((PVar "w") (PVar "derived") (PVar "iface") (PVar "loc") (PVar "types") (PVar "methods")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EVar "ctx") "span"))) (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "impls")) (EBinOp "::" (ERecordCreate "ImplSite" ((fa "isIface" (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (fa "isTypes" (EVar "types")) (fa "isUri" (EFieldAccess (EVar "w") "uri")) (fa "isLoc" (EVar "loc")) (fa "isMethods" (EVar "methods")) (fa "isDerived" (EVar "derived")) (fa "isFirst" (EVar "first")) (fa "isLast" (EVar "last")))) (EUnOp "!" (EFieldAccess (EVar "ctx") "impls")))))))
(DTypeSig false "headTypeKey" (TyFun (TyCon "Walk") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "headTypeKey" ((PVar "w") (PRec "TyCon" ((rf "tyConName" (PVar "name"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyApp" (PVar "f") PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "f")))
(DFunDef false "headTypeKey" ((PVar "w") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "headTypeKey") (EVar "w")) (EVar "t")))
(DFunDef false "headTypeKey" (PWild PWild) (EVar "None"))
(DTypeSig false "recordInstances" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "recordInstances" ((PVar "w") (PVar "loc") (PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DImpl" ((rf "iface" None) (rf "implSource" None) (rf "tys" None)) true) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordImplIfaceUse") (EVar "w")) (EVar "iface")) (EApp (EVar "implIfaceLoc") (EVar "implSource")))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys"))))) (arm (PRec "DData" ((rf "dataName" None) (rf "dataDerives" None)) true) () (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "dataName"))) (EVar "dataDerives"))) (arm (PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeDerives" None)) true) () (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "recordDerive") (EVar "w")) (EVar "newtypeName"))) (EVar "newtypeDerives"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "recordDerive" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "DeriveRef") (TyCon "Unit")))))
(DFunDef false "recordDerive" ((PVar "w") PWild (PCon "DeriveRef" (PVar "iface") (PCon "None"))) (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EVar "iface")))
(DFunDef false "recordDerive" ((PVar "w") (PVar "tyName") (PCon "DeriveRef" (PVar "iface") (PCon "Some" (PVar "l")))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushInstance") (EVar "w")) (EVar "True")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "tyName")))) (EListLit)))))
(DTypeSig false "implHeadsGo" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit")))))))
(DFunDef false "implHeadsGo" ((PVar "w") (PVar "ifaceMid") (PVar "loc") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PList)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EListLit))))) (clause ((PCons (PCon "ImplMethod" (PVar "n") PWild PWild) (PVar "rest")) (PCons (PVar "c") (PVar "cs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImplHead") (EVar "w")) (EVar "ifaceMid")) (EVar "n")) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "c")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "cs"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "recordImplIfaceUse" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "recordImplIfaceUse" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "recordImplIfaceUse" ((PVar "w") (PVar "iface") (PCon "Some" (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "iface")))) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "iface"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l")))))
(DTypeSig false "recordImplHead" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImplHead" ((PVar "w") (PVar "ifaceMid") (PVar "n") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "recordDef") (EFieldAccess (EVar "w") "ctx")) (EApp (EApp (EApp (EVar "mkKey") (EVar "ifaceMid")) (EVar "nsMethod")) (EVar "n"))) (EFieldAccess (EVar "w") "uri")) (EVar "loc")))
(DTypeSig false "walkDeclBody" (TyFun (TyCon "Walk") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "walkDeclBody" ((PVar "w") (PVar "x0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild (PVar "pats") (PVar "body") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTypeSig" PWild PWild (PVar "ty") PWild)) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty")) (rf "edBinds" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "b")) (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EListLit (ELit (LString "bind")) (EFieldAccess (EVar "b") "ebHost"))))) (EVar "edBinds"))))) (clause ((PAs "d" (PRec "DData" ((rf "dataParams" None) (rf "dataParamKinds" None) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "dataParams")) (EVar "dataParamKinds"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkCtorBinders") (EVar "w"))) (EVar "dataCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkVariants") (EVar "w")) (EVar "loc")) (EVar "variants"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeParams" None) (rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" (PVar "fieldTy"))) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "newtypeParams")) (EVar "newtypeParamKinds"))) (DoExpr (EApp (EApp (EVar "walkCtorBinders") (EVar "w")) (EVar "newtypeCtorBinders"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "fieldTy"))) (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasParams" None) (rf "tyAliasParamKinds" None) (rf "tyAliasRhs" (PVar "rhs"))) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "tyAliasParams")) (EVar "tyAliasParamKinds"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "rhs"))))) (clause ((PCon "DEffect" PWild PWild (PVar "domain") (PVar "axes") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EApp (EMethodRef "toList") (EVar "domain")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "axis") (PVar "kind"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "kind")))))) (EVar "axes"))))) (clause ((PCon "DUse" PWild (PVar "path") (PVar "useLoc"))) (EApp (EApp (EApp (EVar "walkImport") (EVar "w")) (EApp (EApp (EVar "withUri") (EFieldAccess (EVar "w") "uri")) (EVar "useLoc"))) (EVar "path"))) (clause ((PRec "DInterface" ((rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) true)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EVar "typarams")) (EVar "typaramKinds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "s") "superHead"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EFieldAccess (EVar "s") "superParams")))))) (EVar "supers"))) (DoExpr (EApp (EApp (EApp (EVar "walkIfaceMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PAs "d" (PRec "DImpl" ((rf "reqs" None) (rf "methods" None)) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordInstances") (EVar "w")) (EVar "loc")) (EVar "d"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkRequire") (EVar "w")) (EVar "loc"))) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EVar "walkImplMethods") (EVar "w")) (EVar "loc")) (EVar "methods"))))) (clause ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "PropParam" PWild PWild PWild (PVar "ty"))) (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty")))) (EVar "params"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EMethodRef "map") (EVar "ppNameLoc")) (EVar "params")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))))) (clause ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "body"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "binds"))) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EBinOp ">>" (EVar "attributeName") (EApp (EVar "recordInert") (EVar "w")))) (EVar "attrs"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "attributeName" (TyFun (TyCon "Attr") (TyCon "String")))
(DFunDef false "attributeName" ((PCon "AttrDeprecated" PWild)) (ELit (LString "deprecated")))
(DFunDef false "attributeName" ((PCon "AttrInline")) (ELit (LString "inline")))
(DFunDef false "attributeName" ((PCon "AttrMustUse")) (ELit (LString "must_use")))
(DFunDef false "attributeName" ((PCon "AttrNoInline")) (ELit (LString "noinline")))
(DTypeSig false "walkCtorBinders" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Unit"))))
(DFunDef false "walkCtorBinders" ((PVar "w") (PVar "binders")) (EApp (EApp (EApp (EVar "walkTyParams") (EVar "w")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "binders"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))) (EVar "binders"))))
(DTypeSig false "walkRequire" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Require") (TyCon "Unit")))))
(DFunDef false "walkRequire" ((PVar "w") (PVar "loc") (PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "r") "requireHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EFieldAccess (EVar "r") "requireArgs")))))
(DTypeSig false "walkVariants" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Unit")))))
(DFunDef false "walkVariants" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Variant" PWild (PVar "payload")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPayload") (EVar "w")) (EVar "loc")) (EVar "payload"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkPayload" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "ConPayload") (TyCon "Unit")))))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConPos" (PVar "tys"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "loc")) (EVar "tys")))
(DFunDef false "walkPayload" ((PVar "w") (PVar "loc") (PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "walkFieldTys") (EVar "w")) (EVar "loc")) (EVar "fields")))
(DTypeSig false "walkFieldTys" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Unit")))))
(DFunDef false "walkFieldTys" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Field" PWild (PVar "ty")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkIfaceMethods" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))
(DFunDef false "walkIfaceMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "IfaceMethod" PWild (PVar "ty") (PVar "mdef") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "loc")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "walkMethodDefault") (EVar "w")) (EVar "loc")) (EVar "mdef"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkMethodDefault" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyCon "Unit")))))
(DFunDef false "walkMethodDefault" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "walkMethodDefault" ((PVar "w") (PVar "loc") (PCon "Some" (PCon "MethodDefault" (PVar "clauses")))) (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EListLit)) (EVar "loc")) (EVar "clauses")))
(DTypeSig false "walkImplMethods" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Unit")))))
(DFunDef false "walkImplMethods" ((PVar "w") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "ImplMethod" PWild (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "loc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "loc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EListLit (EVar "frame"))) (EVar "loc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkImport" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "UsePath") (TyCon "Unit")))))
(DFunDef false "walkImport" (PWild PWild (POr (PCon "UseName" (PList)) (PCon "UseName" (PList PWild)))) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") (PVar "loc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLast") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EApp (EApp (EVar "endToken") (EVar "nm")) (EVar "loc")))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "recordImportMember") (EVar "w")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "walkImport" (PWild PWild (PCon "UseWild" PWild)) (ELit LUnit))
(DFunDef false "walkImport" ((PVar "w") PWild (PCon "UseAlias" PWild (PVar "alias"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "alias")))
(DTypeSig false "recordImportMember" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "Unit")))))
(DFunDef false "recordImportMember" ((PVar "w") (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PVar "alias") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EApp (EVar "useMemberLoc") (EVar "m")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordImported") (EVar "w")) (EVar "srcMod")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "/=" (EVar "alias") (EVar "name")))) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "endToken") (EVar "alias")) (EVar "written"))) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")) (EBinOp "::" (EVar "alias") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "renames")) (EVar "key")))))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "recordImported" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordImported" ((PVar "w") (PVar "srcMod") (PVar "name") (PVar "site")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoLet false false (PVar "key") (EMatch (EApp (EApp (EApp (EVar "memberKey") (EVar "w")) (EVar "srcMod")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "name"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EFieldAccess (EVar "w") "uri")) (EVar "site")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EVar "ctx")) (EFieldAccess (EVar "ctx") "imports")) (EVar "key")) (ETuple (EFieldAccess (EVar "w") "uri") (EVar "site"))))))
(DTypeSig false "memberKey" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "memberKey" ((PVar "w") (PVar "srcMod") (PVar "name")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "me")) (EVar "srcMod")) (EVar "ns")) (EVar "name")))) (EVar "importMemberNamespaces")))
(DTypeSig false "importMemberNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "importMemberNamespaces" () (EListLit (EVar "nsTy") (EVar "nsVal") (EVar "nsMethod") (EVar "nsCtor") (EVar "nsEffect")))
(DTypeSig true "walkExample" (TyFun (TyCon "Walk") (TyFun (TyTuple (TyCon "Decl") (TyCon "DeclPos")) (TyCon "Unit"))))
(DFunDef false "walkExample" ((PVar "w") (PTuple (PVar "d") (PVar "p"))) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "w") "ctx")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "span")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p"))))) (DoExpr (EApp (EApp (EApp (EVar "walkDeclBody") (EVar "w")) (EVar "d")) (EApp (EApp (EVar "nameLocOf") (EFieldAccess (EVar "w") "uri")) (EVar "p"))))))
