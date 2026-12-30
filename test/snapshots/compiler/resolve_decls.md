# META
source_lines=352
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_decls.mdk - the names one top-level declaration reads:
-- `checkDecl`, and the parts of a data, interface, impl and `prop` declaration.

import frontend.ast.{
  variantFieldOrder, variantFieldTys, letBindName, propParamName, Loc(..),
  orElseLoc, writtenLoc, Ty(..), KindAnn(..), firstTyLoc, firstTyLocList,
  Constraint(..), Pat(..), FunClause(..), Expr(..), PropParam(..),
  MethodDefault(..), IfaceMethod(..), Super(..), Require(..), ImplMethod(..),
  Field(..), ConPayload(..), Variant(..), Decl(..), ExternDecl(..),
  authTermNames, implIfaceLoc
}
import support.name_index.{nameTest}
import support.ordmap.{omHasKey}
import frontend.ast_walk.{firstExprLoc}
import list.{replicate, zip}
import support.util.{contains, filterList, dedup, dedupBy}
import frontend.visibility.{ifaceMethodsOf}
import frontend.resolve_definitions.{patsBindings, patGroupDupErrors, findDups}
import frontend.resolve_env.{Env(..), emptyScope, mkScope}
import frontend.resolve_error.{ResError(..), ContextPlace(..)}
import frontend.resolve_exprs.{checkPat, checkExpr, checkLetBind}
import frontend.resolve_refs.{ambiguousIfaceErrors}
import frontend.resolve_types.{
  checkType, checkTypeLost, checkTypeIn, authorityParams, checkKindLabels,
  checkBinderLabels
}

-- ── check_decl ────────────────────────────────────────────────────────────
-- Decl-level entry: `cur` starts at `None` (no enclosing expr span yet); the body's `ELoc`
-- wrappers re-set it as the expr walk descends.
export
checkDecl : Env -> Decl -> List ResError
checkDecl env (DFunDef _ _ pats body _ _) =
  flatMap (checkPat (firstExprLoc body) env) pats
    ++ patGroupDupErrors (firstExprLoc body) "parameter list" pats
    ++ checkExpr None env (mkScope (patsBindings pats)) body
checkDecl env (DLetGroup _ binds) =
  -- top-level where-group: all group names are in scope for every clause body
  -- (mutual recursion).
  flatMap (checkLetBind None env (mkScope (map letBindName binds))) binds
checkDecl env (DTypeSig _ _ t site) = checkType (writtenLoc site) env t
checkDecl env (DExtern (ExternDecl { edTy = t, edLoc = site, ... })) =
  checkType (writtenLoc site) env t
checkDecl env (DData { dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = vs, dataCtorBinders = bs, dataNameLoc = loc, dataCtorLocs = locs }) =
  checkKindLabels env ks
    ++ duplicateTypeParams loc ps
    ++ flatMap (duplicateFields loc) vs
    ++ checkVariants env (authorityParams ps ks) vs (padBinders vs bs)
    ++ unboundHeadVariables
      "data"
      n
      ps
      (variantFreeVars freeTyVars loc ps vs (padBinders vs bs) locs)
    ++ unboundHeadRows
      "data"
      n
      ps
      (variantFreeVars freeRowTails loc ps vs (padBinders vs bs) locs)
checkDecl env (DProp _ _ params _ body) = checkProp env params body
checkDecl env (DTest _ _ _ body) = checkExpr None env emptyScope body
checkDecl env (DInterface { name, typarams, supers, methods, ifaceNameLoc, ... }) =
  duplicateTypeParams ifaceNameLoc typarams
    ++ checkInterfaceDecl env name typarams supers methods
checkDecl env (DImpl { iface, tys, reqs, methods, implSource, ... }) =
  checkImplDecl env iface (implIfaceLoc implSource) tys reqs methods
checkDecl env (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasParamKinds = ks, tyAliasRhs = rhs, tyAliasNameLoc = loc }) =
  checkKindLabels env ks
    ++ duplicateTypeParams loc ps
    ++ checkTypeLost OnAlias (authorityParams ps ks) None env rhs
    ++ unboundHeadVariables "type" n ps (freeNamesAt freeTyVars loc ps [rhs])
    ++ unboundHeadRows "type" n ps (freeNamesAt freeRowTails loc ps [rhs])
checkDecl env (DNewtype { newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeCtorBinders = bs, newtypeFieldTy = fty, newtypeNameLoc = loc }) =
  checkKindLabels env ks
    ++ duplicateTypeParams loc ps
    ++ checkBinderLabels env bs
    ++ duplicateCtorBinders (authorityParams ps ks) bs (firstTyLoc fty)
    ++ checkTypeLost OnField (map fst bs ++ authorityParams ps ks) None env fty
    ++ unboundHeadVariables
      "newtype"
      n
      ps
      (freeNamesAt freeTyVars loc (map fst bs ++ ps) [fty])
    ++ unboundHeadRows
      "newtype"
      n
      ps
      (freeNamesAt freeRowTails loc (map fst bs ++ ps) [fty])
checkDecl env (DAttrib _ inner) = checkDecl env inner
checkDecl _ _ = []

-- One error per variable of [free], at its first occurrence.
unboundHeadVariables : String ->
  String ->
  List String ->
  List (String, Option Loc) ->
  List ResError
unboundHeadVariables keyword name params free =
  map
    ((v, loc) => UnboundHeadVariable keyword name params v loc)
    (dedupBy fst free)

-- One error per row variable of [free], at its first occurrence.
unboundHeadRows : String ->
  String ->
  List String ->
  List (String, Option Loc) ->
  List ResError
unboundHeadRows keyword name params free =
  map ((v, loc) => UnboundHeadRow keyword name params v loc) (dedupBy fst free)

-- The names [free] finds in each constructor's fields outside [params] and the
-- constructor's own binders, at the constructor's name, else at [declLoc].
variantFreeVars : (List String -> Ty -> List String) ->
  Option Loc ->
  List String ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List (Option Loc) ->
  List (String, Option Loc)
variantFreeVars free declLoc params vs binders locs =
  let ats = map (l => orElseLoc l declLoc) locs ++ replicate (length vs) declLoc
  flatMap
    (((v, bs), at) =>
      freeNamesAt free at (map fst bs ++ params) (variantFieldTys v))
    (zip (zip vs binders) ats)

freeNamesAt : (List String -> Ty -> List String) ->
  Option Loc ->
  List String ->
  List Ty ->
  List (String, Option Loc)
freeNamesAt free loc bound tys = map (v => (v, loc)) (flatMap (free bound) tys)

-- The variables [ty] ends a row with that [bound] does not hold.  An authority a
-- label is indexed by is not one: `checkType` refuses that where it is unbound.
freeRowTails : List String -> Ty -> List String
freeRowTails bound ty = filterList (v => not (contains v bound)) (rowTails ty)

rowTails : Ty -> List String
rowTails (TyRow _ tails _) = tails
rowTails (TyEffect _ tails t) = tails ++ rowTails t
rowTails (TyApp f x) = rowTails f ++ rowTails x
rowTails (TyFun a b) = rowTails a ++ rowTails b
rowTails (TyTuple ts) = flatMap rowTails ts
rowTails (TyConstrained _ t) = rowTails t
rowTails (TyNamed _ t _) = rowTails t
rowTails (TyQual t _ _) = rowTails t
rowTails (TyVar _ | TyCon {} | TyAuth _ _) = []

-- The type variables of [ty] that neither [bound] nor a named argument to their
-- left binds.
freeTyVars : List String -> Ty -> List String
freeTyVars bound (TyVar v) = if contains v bound then [] else [v]
freeTyVars bound (TyApp f x) = freeTyVars bound f ++ freeTyVars bound x
freeTyVars bound (TyFun (TyNamed n a _) b) =
  freeTyVars bound a ++ filterList (/= n) (freeTyVars bound b)
freeTyVars bound (TyFun a b) = freeTyVars bound a ++ freeTyVars bound b
freeTyVars bound (TyTuple ts) = flatMap (freeTyVars bound) ts
freeTyVars bound (TyEffect _ _ t) = freeTyVars bound t
freeTyVars bound (TyConstrained cs t) =
  flatMap
      ((Constraint { constraintArgs = args }) =>
        flatMap (freeTyVars bound) args)
      cs
    ++ freeTyVars bound t
freeTyVars bound (TyNamed _ t _) = freeTyVars bound t
freeTyVars bound (TyQual t _ _) = freeTyVars bound t
freeTyVars _ (TyCon {} | TyRow _ _ _ | TyAuth _ _) = []

-- The binder list is positional with the variants; a short list (a decl
-- synthesised without one) reads as "no binders" rather than truncating.
padBinders : List Variant ->
  List (List (String, KindAnn)) ->
  List (List (String, KindAnn))
padBinders [] _ = []
padBinders (_ :: vs) (b :: bs) = b :: padBinders vs bs
padBinders (_ :: vs) [] = [] :: padBinders vs []

checkVariants : Env ->
  List String ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List ResError
checkVariants env bound xs0 xs1 = go xs0 xs1
  where
    go (v :: vs) (bs :: rest) =
      checkBinderLabels env bs
        ++ duplicateCtorBinders bound bs (firstTyLocList (variantFieldTys v))
        ++ checkVariant env (map fst bs ++ bound) v
        ++ go vs rest
    go _ _ = []

-- A constructor's binders are one binding group with the head's authority
-- parameters: a binder spelled like a parameter would shadow the parameter
-- every field's `@p` was written against, so it is a duplicate, as a binder
-- repeated in the same list is.
duplicateCtorBinders : List String ->
  List (String, KindAnn) ->
  Option Loc ->
  List ResError
duplicateCtorBinders bound binders loc =
  map
    (n => DuplicateBinder "constructor" n loc)
    (findDups bound (map fst binders))

-- A parameter named twice leaves every occurrence in the body ambiguous between
-- the two positions.
duplicateTypeParams : Option Loc -> List String -> List ResError
duplicateTypeParams loc ps =
  map (n => DuplicateBinder "type parameter list" n loc) (findDups [] ps)

-- A field is read by its name, so one constructor declares a name once.
duplicateFields : Option Loc -> Variant -> List ResError
duplicateFields loc v =
  map
    (n => DuplicateBinder "constructor" n loc)
    (findDups [] (flatMap snd (variantFieldOrder v)))

checkVariant : Env -> List String -> Variant -> List ResError
checkVariant env bound (Variant _ (ConPos tys)) =
  flatMap (checkTypeLost OnField bound None env) tys
checkVariant env bound (Variant _ (ConNamed fs _)) =
  flatMap (checkFieldType env bound) fs

checkFieldType : Env -> List String -> Field -> List ResError
checkFieldType env bound (Field _ t) = checkTypeLost OnField bound None env t

checkProp : Env -> List PropParam -> Expr -> List ResError
checkProp env params body =
  flatMap (checkPropParamTy env) params
    ++ checkExpr None env (mkScope (map propParamName params)) body

checkPropParamTy : Env -> PropParam -> List ResError
checkPropParamTy env (PropParam _ site _ t) = checkType (writtenLoc site) env t

checkInterfaceDecl : Env ->
  String ->
  List String ->
  List Super ->
  List IfaceMethod ->
  List ResError
checkInterfaceDecl env name typarams supers methods =
  flatMap (checkSuper env name typarams) supers
    ++ flatMap (checkIfaceMethod env) methods

checkSuper : Env -> String -> List String -> Super -> List ResError
checkSuper env name typarams (Super { superHead = iface, superParams = params, superLoc = loc, ... }) =
  let unbound = filterList (p => not (contains p typarams)) (dedup params)
  let headErrors =
    if omHasKey iface env.interfaces then
      ambiguousIfaceErrors env iface loc
    else
      [UnknownInterface iface loc]
  headErrors ++ map (v => UnboundSuperVariable name v typarams loc) unbound

checkIfaceMethod : Env -> IfaceMethod -> List ResError
checkIfaceMethod env (IfaceMethod _ t None site) = checkType site env t
checkIfaceMethod env (IfaceMethod _ t (Some (MethodDefault clauses)) site) =
  checkType site env t ++ flatMap (checkDefaultClause env) clauses

checkDefaultClause : Env -> FunClause -> List ResError
checkDefaultClause env (FunClause pats body) = checkClauseBody env pats body

checkClauseBody : Env -> List Pat -> Expr -> List ResError
checkClauseBody env pats body =
  flatMap (checkPat (firstExprLoc body) env) pats
    ++ patGroupDupErrors (firstExprLoc body) "parameter list" pats
    ++ checkExpr None env (mkScope (patsBindings pats)) body

-- [loc] is the span of the interface name in the head.
--
-- No `omHasKey iface env.interfaces` guard is needed to keep this from
-- double-reporting alongside `UnknownInterface`: the scope's interface
-- namespace and `env.interfaces`' `iaIfaces` both narrow one import's
-- `pathBoundNames` to its module's exported interfaces through
-- `filterNsInSetFor` (`frontend/visibility.mdk` holds the one definition of
-- each), so an ambiguous interface is necessarily in scope and the two
-- verdicts are mutually exclusive.
--
-- An ambiguous head names no single interface, so its methods are not checked
-- for membership: `ifaceMethodsOf` would answer for whichever same-named
-- interface was imported first, and report a member of the other as foreign.
checkImplDecl : Env ->
  String ->
  Option Loc ->
  List Ty ->
  List Require ->
  List ImplMethod ->
  List ResError
checkImplDecl env iface loc tyargs reqs methods =
  let ambiguous = ambiguousIfaceErrors env iface loc
  let membership = match ambiguous
    [] => checkImplIface env iface loc methods
    _ => []
  let headVars = flatMap tyNames tyargs
  -- A head's own qualifier stands: a qualified head is the type under the
  -- qualifier (docs/spec/DICT-SEMANTICS.md §3).
  flatMap (checkTypeIn [] loc env) tyargs
    ++ flatMap (checkRequire env iface headVars) reqs
    ++ flatMap (checkImplMethod env) methods
    ++ membership
    ++ ambiguous

-- The variables an impl head type binds: its type variables, its row tails and
-- the authorities it names.
tyNames : Ty -> List String
tyNames ty = freeTyVars [] ty ++ rowNames ty

rowNames : Ty -> List String
rowNames (TyRow _ tails _) = tails
rowNames (TyAuth ps _) = authTermNames ps
rowNames (TyApp f x) = rowNames f ++ rowNames x
rowNames (TyFun a b) = rowNames a ++ rowNames b
rowNames (TyTuple ts) = flatMap rowNames ts
rowNames (TyEffect _ tails t) = tails ++ rowNames t
rowNames (TyConstrained _ t) = rowNames t
rowNames (TyNamed _ t _) = rowNames t
rowNames (TyQual t ps _) = authTermNames ps ++ rowNames t
rowNames (TyVar _ | TyCon {}) = []

-- [implIface] and [headVars] are the interface and the variables of the impl's
-- head.
checkRequire : Env -> String -> List String -> Require -> List ResError
checkRequire env implIface headVars (Require { requireHead = iface, requireArgs = tys, requireLoc = loc }) =
  (if omHasKey iface env.interfaces then
      ambiguousIfaceErrors env iface loc
    else
      [UnknownInterface iface loc])
    ++ flatMap (checkTypeLost InsideType [] None env) tys
    ++ map
      (v => UnboundRequireVariable iface implIface v loc)
      (dedup (flatMap (freeTyVars headVars) tys))

checkImplMethod : Env -> ImplMethod -> List ResError
checkImplMethod env (ImplMethod _ pats body) = checkClauseBody env pats body

checkImplIface : Env -> String -> Option Loc -> List ImplMethod -> List ResError
checkImplIface env iface loc methods
  | not (omHasKey iface env.interfaces) = [UnknownInterface iface loc]
  | otherwise =
    flatMap
      (checkMethodMember
        iface
        (nameTest (ifaceMethodsOf iface env.ifaceMethods)))
      methods

checkMethodMember : String -> (String -> Bool) -> ImplMethod -> List ResError
checkMethodMember iface isKnown (ImplMethod mname _ body) =
  if isKnown mname then
    []
  else
    [MethodNotInInterface mname iface (firstExprLoc body)]
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "variantFieldOrder" false) (mem "variantFieldTys" false) (mem "letBindName" false) (mem "propParamName" false) (mem "Loc" true) (mem "orElseLoc" false) (mem "writtenLoc" false) (mem "Ty" true) (mem "KindAnn" true) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "Constraint" true) (mem "Pat" true) (mem "FunClause" true) (mem "Expr" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "authTermNames" false) (mem "implIfaceLoc" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nameTest" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "dedup" false) (mem "dedupBy" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ifaceMethodsOf" false))))
(DUse false (UseGroup ("frontend" "resolve_definitions") ((mem "patsBindings" false) (mem "patGroupDupErrors" false) (mem "findDups" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "emptyScope" false) (mem "mkScope" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "ContextPlace" true))))
(DUse false (UseGroup ("frontend" "resolve_exprs") ((mem "checkPat" false) (mem "checkExpr" false) (mem "checkLetBind" false))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "ambiguousIfaceErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_types") ((mem "checkType" false) (mem "checkTypeLost" false) (mem "checkTypeIn" false) (mem "authorityParams" false) (mem "checkKindLabels" false) (mem "checkBinderLabels" false))))
(DTypeSig true "checkDecl" (TyFun (TyCon "Env") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DFunDef" PWild PWild (PVar "pats") (PVar "body") PWild PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EApp (EVar "firstExprLoc") (EVar "body"))) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EVar "patsBindings") (EVar "pats")))) (EVar "body"))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkLetBind") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))))) (EVar "binds")))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DTypeSig" PWild PWild (PVar "t") (PVar "site"))) (EApp (EApp (EApp (EVar "checkType") (EApp (EVar "writtenLoc") (EVar "site"))) (EVar "env")) (EVar "t")))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "t")) (rf "edLoc" (PVar "site"))) true))) (EApp (EApp (EApp (EVar "checkType") (EApp (EVar "writtenLoc") (EVar "site"))) (EVar "env")) (EVar "t")))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataCtorBinders" (PVar "bs")) (rf "dataNameLoc" (PVar "loc")) (rf "dataCtorLocs" (PVar "locs"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkKindLabels") (EVar "env")) (EVar "ks")) (EApp (EApp (EVar "duplicateTypeParams") (EVar "loc")) (EVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "duplicateFields") (EVar "loc"))) (EVar "vs"))) (EApp (EApp (EApp (EApp (EVar "checkVariants") (EVar "env")) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))) (EVar "vs")) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs")))) (EApp (EApp (EApp (EApp (EVar "unboundHeadVariables") (ELit (LString "data"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantFreeVars") (EVar "freeTyVars")) (EVar "loc")) (EVar "ps")) (EVar "vs")) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs"))) (EVar "locs")))) (EApp (EApp (EApp (EApp (EVar "unboundHeadRows") (ELit (LString "data"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantFreeVars") (EVar "freeRowTails")) (EVar "loc")) (EVar "ps")) (EVar "vs")) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs"))) (EVar "locs")))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "checkProp") (EVar "env")) (EVar "params")) (EVar "body")))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EVar "emptyScope")) (EVar "body")))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "supers" None) (rf "methods" None) (rf "ifaceNameLoc" None)) true)) (EBinOp "++" (EApp (EApp (EVar "duplicateTypeParams") (EVar "ifaceNameLoc")) (EVar "typarams")) (EApp (EApp (EApp (EApp (EApp (EVar "checkInterfaceDecl") (EVar "env")) (EVar "name")) (EVar "typarams")) (EVar "supers")) (EVar "methods"))))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implSource" None)) true)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplDecl") (EVar "env")) (EVar "iface")) (EApp (EVar "implIfaceLoc") (EVar "implSource"))) (EVar "tys")) (EVar "reqs")) (EVar "methods")))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasNameLoc" (PVar "loc"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkKindLabels") (EVar "env")) (EVar "ks")) (EApp (EApp (EVar "duplicateTypeParams") (EVar "loc")) (EVar "ps"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnAlias")) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))) (EVar "None")) (EVar "env")) (EVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "unboundHeadVariables") (ELit (LString "type"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeTyVars")) (EVar "loc")) (EVar "ps")) (EListLit (EVar "rhs"))))) (EApp (EApp (EApp (EApp (EVar "unboundHeadRows") (ELit (LString "type"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeRowTails")) (EVar "loc")) (EVar "ps")) (EListLit (EVar "rhs"))))))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtorBinders" (PVar "bs")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeNameLoc" (PVar "loc"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkKindLabels") (EVar "env")) (EVar "ks")) (EApp (EApp (EVar "duplicateTypeParams") (EVar "loc")) (EVar "ps"))) (EApp (EApp (EVar "checkBinderLabels") (EVar "env")) (EVar "bs"))) (EApp (EApp (EApp (EVar "duplicateCtorBinders") (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))) (EVar "bs")) (EApp (EVar "firstTyLoc") (EVar "fty")))) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnField")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs")) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks")))) (EVar "None")) (EVar "env")) (EVar "fty"))) (EApp (EApp (EApp (EApp (EVar "unboundHeadVariables") (ELit (LString "newtype"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeTyVars")) (EVar "loc")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs")) (EVar "ps"))) (EListLit (EVar "fty"))))) (EApp (EApp (EApp (EApp (EVar "unboundHeadRows") (ELit (LString "newtype"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeRowTails")) (EVar "loc")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs")) (EVar "ps"))) (EListLit (EVar "fty"))))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DAttrib" PWild (PVar "inner"))) (EApp (EApp (EVar "checkDecl") (EVar "env")) (EVar "inner")))
(DFunDef false "checkDecl" (PWild PWild) (EListLit))
(DTypeSig false "unboundHeadVariables" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundHeadVariables" ((PVar "keyword") (PVar "name") (PVar "params") (PVar "free")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "v") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EVar "UnboundHeadVariable") (EVar "keyword")) (EVar "name")) (EVar "params")) (EVar "v")) (EVar "loc")))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EVar "free"))))
(DTypeSig false "unboundHeadRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundHeadRows" ((PVar "keyword") (PVar "name") (PVar "params") (PVar "free")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "v") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EVar "UnboundHeadRow") (EVar "keyword")) (EVar "name")) (EVar "params")) (EVar "v")) (EVar "loc")))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EVar "free"))))
(DTypeSig false "variantFreeVars" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))))
(DFunDef false "variantFreeVars" ((PVar "free") (PVar "declLoc") (PVar "params") (PVar "vs") (PVar "binders") (PVar "locs")) (EBlock (DoLet false false (PVar "ats") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "declLoc")))) (EVar "locs")) (EApp (EApp (EVar "replicate") (EApp (EVar "length") (EVar "vs"))) (EVar "declLoc")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PTuple (PVar "v") (PVar "bs")) (PVar "at"))) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "free")) (EVar "at")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs")) (EVar "params"))) (EApp (EVar "variantFieldTys") (EVar "v"))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "zip") (EVar "vs")) (EVar "binders"))) (EVar "ats"))))))
(DTypeSig false "freeNamesAt" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "freeNamesAt" ((PVar "free") (PVar "loc") (PVar "bound") (PVar "tys")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "v") (EVar "loc")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "free") (EVar "bound"))) (EVar "tys"))))
(DTypeSig false "freeRowTails" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeRowTails" ((PVar "bound") (PVar "ty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "v")) (EVar "bound"))))) (EApp (EVar "rowTails") (EVar "ty"))))
(DTypeSig false "rowTails" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rowTails" ((PCon "TyRow" PWild (PVar "tails") PWild)) (EVar "tails"))
(DFunDef false "rowTails" ((PCon "TyEffect" PWild (PVar "tails") (PVar "t"))) (EBinOp "++" (EVar "tails") (EApp (EVar "rowTails") (EVar "t"))))
(DFunDef false "rowTails" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "rowTails") (EVar "f")) (EApp (EVar "rowTails") (EVar "x"))))
(DFunDef false "rowTails" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "rowTails") (EVar "a")) (EApp (EVar "rowTails") (EVar "b"))))
(DFunDef false "rowTails" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "rowTails")) (EVar "ts")))
(DFunDef false "rowTails" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "rowTails") (EVar "t")))
(DFunDef false "rowTails" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "rowTails") (EVar "t")))
(DFunDef false "rowTails" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "rowTails") (EVar "t")))
(DFunDef false "rowTails" ((POr (PCon "TyVar" PWild) (PRec "TyCon" () false) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "freeTyVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyVar" (PVar "v"))) (EIf (EApp (EApp (EVar "contains") (EVar "v")) (EVar "bound")) (EListLit) (EListLit (EVar "v"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "f")) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "x"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") PWild) (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "n")))) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "b")))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeTyVars") (EVar "bound"))) (EVar "ts")))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t")))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeTyVars") (EVar "bound"))) (EVar "args")))) (EVar "cs")) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t")))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t")))
(DFunDef false "freeTyVars" (PWild (POr (PRec "TyCon" () false) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "padBinders" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBinders" ((PList) PWild) (EListLit))
(DFunDef false "padBinders" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBinders" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EListLit))))
(DTypeSig false "checkVariants" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkVariants" ((PVar "env") (PVar "bound") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "bs") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkBinderLabels") (EVar "env")) (EVar "bs")) (EApp (EApp (EApp (EVar "duplicateCtorBinders") (EVar "bound")) (EVar "bs")) (EApp (EVar "firstTyLocList") (EApp (EVar "variantFieldTys") (EVar "v"))))) (EApp (EApp (EApp (EVar "checkVariant") (EVar "env")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs")) (EVar "bound"))) (EVar "v"))) (EApp (EApp (EVar "go") (EVar "vs")) (EVar "rest")))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "duplicateCtorBinders" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "duplicateCtorBinders" ((PVar "bound") (PVar "binders") (PVar "loc")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "DuplicateBinder") (ELit (LString "constructor"))) (EVar "n")) (EVar "loc")))) (EApp (EApp (EVar "findDups") (EVar "bound")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "binders")))))
(DTypeSig false "duplicateTypeParams" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "duplicateTypeParams" ((PVar "loc") (PVar "ps")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "DuplicateBinder") (ELit (LString "type parameter list"))) (EVar "n")) (EVar "loc")))) (EApp (EApp (EVar "findDups") (EListLit)) (EVar "ps"))))
(DTypeSig false "duplicateFields" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "duplicateFields" ((PVar "loc") (PVar "v")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "DuplicateBinder") (ELit (LString "constructor"))) (EVar "n")) (EVar "loc")))) (EApp (EApp (EVar "findDups") (EListLit)) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "variantFieldOrder") (EVar "v"))))))
(DTypeSig false "checkVariant" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkVariant" ((PVar "env") (PVar "bound") (PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnField")) (EVar "bound")) (EVar "None")) (EVar "env"))) (EVar "tys")))
(DFunDef false "checkVariant" ((PVar "env") (PVar "bound") (PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkFieldType") (EVar "env")) (EVar "bound"))) (EVar "fs")))
(DTypeSig false "checkFieldType" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Field") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkFieldType" ((PVar "env") (PVar "bound") (PCon "Field" PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnField")) (EVar "bound")) (EVar "None")) (EVar "env")) (EVar "t")))
(DTypeSig false "checkProp" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkProp" ((PVar "env") (PVar "params") (PVar "body")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "checkPropParamTy") (EVar "env"))) (EVar "params")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EApp (EVar "map") (EVar "propParamName")) (EVar "params")))) (EVar "body"))))
(DTypeSig false "checkPropParamTy" (TyFun (TyCon "Env") (TyFun (TyCon "PropParam") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkPropParamTy" ((PVar "env") (PCon "PropParam" PWild (PVar "site") PWild (PVar "t"))) (EApp (EApp (EApp (EVar "checkType") (EApp (EVar "writtenLoc") (EVar "site"))) (EVar "env")) (EVar "t")))
(DTypeSig false "checkInterfaceDecl" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkInterfaceDecl" ((PVar "env") (PVar "name") (PVar "typarams") (PVar "supers") (PVar "methods")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkSuper") (EVar "env")) (EVar "name")) (EVar "typarams"))) (EVar "supers")) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkIfaceMethod") (EVar "env"))) (EVar "methods"))))
(DTypeSig false "checkSuper" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkSuper" ((PVar "env") (PVar "name") (PVar "typarams") (PRec "Super" ((rf "superHead" (PVar "iface")) (rf "superParams" (PVar "params")) (rf "superLoc" (PVar "loc"))) true)) (EBlock (DoLet false false (PVar "unbound") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "p")) (EVar "typarams"))))) (EApp (EVar "dedup") (EVar "params")))) (DoLet false false (PVar "headErrors") (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc"))))) (DoExpr (EBinOp "++" (EVar "headErrors") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "UnboundSuperVariable") (EVar "name")) (EVar "v")) (EVar "typarams")) (EVar "loc")))) (EVar "unbound"))))))
(DTypeSig false "checkIfaceMethod" (TyFun (TyCon "Env") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkIfaceMethod" ((PVar "env") (PCon "IfaceMethod" PWild (PVar "t") (PCon "None") (PVar "site"))) (EApp (EApp (EApp (EVar "checkType") (EVar "site")) (EVar "env")) (EVar "t")))
(DFunDef false "checkIfaceMethod" ((PVar "env") (PCon "IfaceMethod" PWild (PVar "t") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "site"))) (EBinOp "++" (EApp (EApp (EApp (EVar "checkType") (EVar "site")) (EVar "env")) (EVar "t")) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkDefaultClause") (EVar "env"))) (EVar "clauses"))))
(DTypeSig false "checkDefaultClause" (TyFun (TyCon "Env") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkDefaultClause" ((PVar "env") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "checkClauseBody") (EVar "env")) (EVar "pats")) (EVar "body")))
(DTypeSig false "checkClauseBody" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkClauseBody" ((PVar "env") (PVar "pats") (PVar "body")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EApp (EVar "firstExprLoc") (EVar "body"))) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EVar "patsBindings") (EVar "pats")))) (EVar "body"))))
(DTypeSig false "checkImplDecl" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ResError")))))))))
(DFunDef false "checkImplDecl" ((PVar "env") (PVar "iface") (PVar "loc") (PVar "tyargs") (PVar "reqs") (PVar "methods")) (EBlock (DoLet false false (PVar "ambiguous") (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc"))) (DoLet false false (PVar "membership") (EMatch (EVar "ambiguous") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "checkImplIface") (EVar "env")) (EVar "iface")) (EVar "loc")) (EVar "methods"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "headVars") (EApp (EApp (EVar "flatMap") (EVar "tyNames")) (EVar "tyargs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkTypeIn") (EListLit)) (EVar "loc")) (EVar "env"))) (EVar "tyargs")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkRequire") (EVar "env")) (EVar "iface")) (EVar "headVars"))) (EVar "reqs"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkImplMethod") (EVar "env"))) (EVar "methods"))) (EVar "membership")) (EVar "ambiguous")))))
(DTypeSig false "tyNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyNames" ((PVar "ty")) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EListLit)) (EVar "ty")) (EApp (EVar "rowNames") (EVar "ty"))))
(DTypeSig false "rowNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rowNames" ((PCon "TyRow" PWild (PVar "tails") PWild)) (EVar "tails"))
(DFunDef false "rowNames" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EVar "authTermNames") (EVar "ps")))
(DFunDef false "rowNames" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "rowNames") (EVar "f")) (EApp (EVar "rowNames") (EVar "x"))))
(DFunDef false "rowNames" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "rowNames") (EVar "a")) (EApp (EVar "rowNames") (EVar "b"))))
(DFunDef false "rowNames" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "rowNames")) (EVar "ts")))
(DFunDef false "rowNames" ((PCon "TyEffect" PWild (PVar "tails") (PVar "t"))) (EBinOp "++" (EVar "tails") (EApp (EVar "rowNames") (EVar "t"))))
(DFunDef false "rowNames" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "rowNames") (EVar "t")))
(DFunDef false "rowNames" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "rowNames") (EVar "t")))
(DFunDef false "rowNames" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EBinOp "++" (EApp (EVar "authTermNames") (EVar "ps")) (EApp (EVar "rowNames") (EVar "t"))))
(DFunDef false "rowNames" ((POr (PCon "TyVar" PWild) (PRec "TyCon" () false))) (EListLit))
(DTypeSig false "checkRequire" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkRequire" ((PVar "env") (PVar "implIface") (PVar "headVars") (PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "tys")) (rf "requireLoc" (PVar "loc"))) false)) (EBinOp "++" (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "InsideType")) (EListLit)) (EVar "None")) (EVar "env"))) (EVar "tys"))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "UnboundRequireVariable") (EVar "iface")) (EVar "implIface")) (EVar "v")) (EVar "loc")))) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EApp (EVar "freeTyVars") (EVar "headVars"))) (EVar "tys"))))))
(DTypeSig false "checkImplMethod" (TyFun (TyCon "Env") (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkImplMethod" ((PVar "env") (PCon "ImplMethod" PWild (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "checkClauseBody") (EVar "env")) (EVar "pats")) (EVar "body")))
(DTypeSig false "checkImplIface" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkImplIface" ((PVar "env") (PVar "iface") (PVar "loc") (PVar "methods")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces"))) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkMethodMember") (EVar "iface")) (EApp (EVar "nameTest") (EApp (EApp (EVar "ifaceMethodsOf") (EVar "iface")) (EFieldAccess (EVar "env") "ifaceMethods"))))) (EVar "methods")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkMethodMember" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkMethodMember" ((PVar "iface") (PVar "isKnown") (PCon "ImplMethod" (PVar "mname") PWild (PVar "body"))) (EIf (EApp (EVar "isKnown") (EVar "mname")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "MethodNotInInterface") (EVar "mname")) (EVar "iface")) (EApp (EVar "firstExprLoc") (EVar "body"))))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "variantFieldOrder" false) (mem "variantFieldTys" false) (mem "letBindName" false) (mem "propParamName" false) (mem "Loc" true) (mem "orElseLoc" false) (mem "writtenLoc" false) (mem "Ty" true) (mem "KindAnn" true) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "Constraint" true) (mem "Pat" true) (mem "FunClause" true) (mem "Expr" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "authTermNames" false) (mem "implIfaceLoc" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nameTest" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "dedup" false) (mem "dedupBy" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ifaceMethodsOf" false))))
(DUse false (UseGroup ("frontend" "resolve_definitions") ((mem "patsBindings" false) (mem "patGroupDupErrors" false) (mem "findDups" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "emptyScope" false) (mem "mkScope" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "ContextPlace" true))))
(DUse false (UseGroup ("frontend" "resolve_exprs") ((mem "checkPat" false) (mem "checkExpr" false) (mem "checkLetBind" false))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "ambiguousIfaceErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_types") ((mem "checkType" false) (mem "checkTypeLost" false) (mem "checkTypeIn" false) (mem "authorityParams" false) (mem "checkKindLabels" false) (mem "checkBinderLabels" false))))
(DTypeSig true "checkDecl" (TyFun (TyCon "Env") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DFunDef" PWild PWild (PVar "pats") (PVar "body") PWild PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EApp (EVar "firstExprLoc") (EVar "body"))) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EVar "patsBindings") (EVar "pats")))) (EVar "body"))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkLetBind") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))))) (EVar "binds")))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DTypeSig" PWild PWild (PVar "t") (PVar "site"))) (EApp (EApp (EApp (EVar "checkType") (EApp (EVar "writtenLoc") (EVar "site"))) (EVar "env")) (EVar "t")))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "t")) (rf "edLoc" (PVar "site"))) true))) (EApp (EApp (EApp (EVar "checkType") (EApp (EVar "writtenLoc") (EVar "site"))) (EVar "env")) (EVar "t")))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataCtorBinders" (PVar "bs")) (rf "dataNameLoc" (PVar "loc")) (rf "dataCtorLocs" (PVar "locs"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkKindLabels") (EVar "env")) (EVar "ks")) (EApp (EApp (EVar "duplicateTypeParams") (EVar "loc")) (EVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "duplicateFields") (EVar "loc"))) (EVar "vs"))) (EApp (EApp (EApp (EApp (EVar "checkVariants") (EVar "env")) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))) (EVar "vs")) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs")))) (EApp (EApp (EApp (EApp (EVar "unboundHeadVariables") (ELit (LString "data"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantFreeVars") (EVar "freeTyVars")) (EVar "loc")) (EVar "ps")) (EVar "vs")) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs"))) (EVar "locs")))) (EApp (EApp (EApp (EApp (EVar "unboundHeadRows") (ELit (LString "data"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantFreeVars") (EVar "freeRowTails")) (EVar "loc")) (EVar "ps")) (EVar "vs")) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs"))) (EVar "locs")))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "checkProp") (EVar "env")) (EVar "params")) (EVar "body")))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EVar "emptyScope")) (EVar "body")))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "supers" None) (rf "methods" None) (rf "ifaceNameLoc" None)) true)) (EBinOp "++" (EApp (EApp (EVar "duplicateTypeParams") (EVar "ifaceNameLoc")) (EVar "typarams")) (EApp (EApp (EApp (EApp (EApp (EVar "checkInterfaceDecl") (EVar "env")) (EVar "name")) (EVar "typarams")) (EVar "supers")) (EVar "methods"))))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implSource" None)) true)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplDecl") (EVar "env")) (EVar "iface")) (EApp (EVar "implIfaceLoc") (EVar "implSource"))) (EVar "tys")) (EVar "reqs")) (EVar "methods")))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasNameLoc" (PVar "loc"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkKindLabels") (EVar "env")) (EVar "ks")) (EApp (EApp (EVar "duplicateTypeParams") (EVar "loc")) (EVar "ps"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnAlias")) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))) (EVar "None")) (EVar "env")) (EVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "unboundHeadVariables") (ELit (LString "type"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeTyVars")) (EVar "loc")) (EVar "ps")) (EListLit (EVar "rhs"))))) (EApp (EApp (EApp (EApp (EVar "unboundHeadRows") (ELit (LString "type"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeRowTails")) (EVar "loc")) (EVar "ps")) (EListLit (EVar "rhs"))))))
(DFunDef false "checkDecl" ((PVar "env") (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtorBinders" (PVar "bs")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeNameLoc" (PVar "loc"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkKindLabels") (EVar "env")) (EVar "ks")) (EApp (EApp (EVar "duplicateTypeParams") (EVar "loc")) (EVar "ps"))) (EApp (EApp (EVar "checkBinderLabels") (EVar "env")) (EVar "bs"))) (EApp (EApp (EApp (EVar "duplicateCtorBinders") (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))) (EVar "bs")) (EApp (EVar "firstTyLoc") (EVar "fty")))) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnField")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs")) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks")))) (EVar "None")) (EVar "env")) (EVar "fty"))) (EApp (EApp (EApp (EApp (EVar "unboundHeadVariables") (ELit (LString "newtype"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeTyVars")) (EVar "loc")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs")) (EVar "ps"))) (EListLit (EVar "fty"))))) (EApp (EApp (EApp (EApp (EVar "unboundHeadRows") (ELit (LString "newtype"))) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "freeRowTails")) (EVar "loc")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs")) (EVar "ps"))) (EListLit (EVar "fty"))))))
(DFunDef false "checkDecl" ((PVar "env") (PCon "DAttrib" PWild (PVar "inner"))) (EApp (EApp (EVar "checkDecl") (EVar "env")) (EVar "inner")))
(DFunDef false "checkDecl" (PWild PWild) (EListLit))
(DTypeSig false "unboundHeadVariables" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundHeadVariables" ((PVar "keyword") (PVar "name") (PVar "params") (PVar "free")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "v") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EVar "UnboundHeadVariable") (EVar "keyword")) (EVar "name")) (EVar "params")) (EVar "v")) (EVar "loc")))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EVar "free"))))
(DTypeSig false "unboundHeadRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundHeadRows" ((PVar "keyword") (PVar "name") (PVar "params") (PVar "free")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "v") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EVar "UnboundHeadRow") (EVar "keyword")) (EVar "name")) (EVar "params")) (EVar "v")) (EVar "loc")))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EVar "free"))))
(DTypeSig false "variantFreeVars" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))))
(DFunDef false "variantFreeVars" ((PVar "free") (PVar "declLoc") (PVar "params") (PVar "vs") (PVar "binders") (PVar "locs")) (EBlock (DoLet false false (PVar "ats") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "declLoc")))) (EVar "locs")) (EApp (EApp (EVar "replicate") (EApp (EMethodRef "length") (EVar "vs"))) (EVar "declLoc")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PTuple (PVar "v") (PVar "bs")) (PVar "at"))) (EApp (EApp (EApp (EApp (EVar "freeNamesAt") (EVar "free")) (EVar "at")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs")) (EVar "params"))) (EApp (EVar "variantFieldTys") (EVar "v"))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "zip") (EVar "vs")) (EVar "binders"))) (EVar "ats"))))))
(DTypeSig false "freeNamesAt" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "freeNamesAt" ((PVar "free") (PVar "loc") (PVar "bound") (PVar "tys")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "v") (EVar "loc")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "free") (EVar "bound"))) (EVar "tys"))))
(DTypeSig false "freeRowTails" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeRowTails" ((PVar "bound") (PVar "ty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "v")) (EVar "bound"))))) (EApp (EVar "rowTails") (EVar "ty"))))
(DTypeSig false "rowTails" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rowTails" ((PCon "TyRow" PWild (PVar "tails") PWild)) (EVar "tails"))
(DFunDef false "rowTails" ((PCon "TyEffect" PWild (PVar "tails") (PVar "t"))) (EBinOp "++" (EVar "tails") (EApp (EVar "rowTails") (EVar "t"))))
(DFunDef false "rowTails" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "rowTails") (EVar "f")) (EApp (EVar "rowTails") (EVar "x"))))
(DFunDef false "rowTails" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "rowTails") (EVar "a")) (EApp (EVar "rowTails") (EVar "b"))))
(DFunDef false "rowTails" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "rowTails")) (EVar "ts")))
(DFunDef false "rowTails" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "rowTails") (EVar "t")))
(DFunDef false "rowTails" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "rowTails") (EVar "t")))
(DFunDef false "rowTails" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "rowTails") (EVar "t")))
(DFunDef false "rowTails" ((POr (PCon "TyVar" PWild) (PRec "TyCon" () false) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "freeTyVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyVar" (PVar "v"))) (EIf (EApp (EApp (EVar "contains") (EVar "v")) (EVar "bound")) (EListLit) (EListLit (EVar "v"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "f")) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "x"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") PWild) (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "n")))) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "b")))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeTyVars") (EVar "bound"))) (EVar "ts")))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t")))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeTyVars") (EVar "bound"))) (EVar "args")))) (EVar "cs")) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t"))))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t")))
(DFunDef false "freeTyVars" ((PVar "bound") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "freeTyVars") (EVar "bound")) (EVar "t")))
(DFunDef false "freeTyVars" (PWild (POr (PRec "TyCon" () false) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "padBinders" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBinders" ((PList) PWild) (EListLit))
(DFunDef false "padBinders" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBinders") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBinders" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBinders") (EVar "vs")) (EListLit))))
(DTypeSig false "checkVariants" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkVariants" ((PVar "env") (PVar "bound") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "bs") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "checkBinderLabels") (EVar "env")) (EVar "bs")) (EApp (EApp (EApp (EVar "duplicateCtorBinders") (EVar "bound")) (EVar "bs")) (EApp (EVar "firstTyLocList") (EApp (EVar "variantFieldTys") (EVar "v"))))) (EApp (EApp (EApp (EVar "checkVariant") (EVar "env")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs")) (EVar "bound"))) (EVar "v"))) (EApp (EApp (EVar "go") (EVar "vs")) (EVar "rest")))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "duplicateCtorBinders" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "duplicateCtorBinders" ((PVar "bound") (PVar "binders") (PVar "loc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "DuplicateBinder") (ELit (LString "constructor"))) (EVar "n")) (EVar "loc")))) (EApp (EApp (EVar "findDups") (EVar "bound")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "binders")))))
(DTypeSig false "duplicateTypeParams" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "duplicateTypeParams" ((PVar "loc") (PVar "ps")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "DuplicateBinder") (ELit (LString "type parameter list"))) (EVar "n")) (EVar "loc")))) (EApp (EApp (EVar "findDups") (EListLit)) (EVar "ps"))))
(DTypeSig false "duplicateFields" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "duplicateFields" ((PVar "loc") (PVar "v")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "DuplicateBinder") (ELit (LString "constructor"))) (EVar "n")) (EVar "loc")))) (EApp (EApp (EVar "findDups") (EListLit)) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "variantFieldOrder") (EVar "v"))))))
(DTypeSig false "checkVariant" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkVariant" ((PVar "env") (PVar "bound") (PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnField")) (EVar "bound")) (EVar "None")) (EVar "env"))) (EVar "tys")))
(DFunDef false "checkVariant" ((PVar "env") (PVar "bound") (PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkFieldType") (EVar "env")) (EVar "bound"))) (EVar "fs")))
(DTypeSig false "checkFieldType" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Field") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkFieldType" ((PVar "env") (PVar "bound") (PCon "Field" PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "OnField")) (EVar "bound")) (EVar "None")) (EVar "env")) (EVar "t")))
(DTypeSig false "checkProp" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkProp" ((PVar "env") (PVar "params") (PVar "body")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkPropParamTy") (EVar "env"))) (EVar "params")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EApp (EMethodRef "map") (EVar "propParamName")) (EVar "params")))) (EVar "body"))))
(DTypeSig false "checkPropParamTy" (TyFun (TyCon "Env") (TyFun (TyCon "PropParam") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkPropParamTy" ((PVar "env") (PCon "PropParam" PWild (PVar "site") PWild (PVar "t"))) (EApp (EApp (EApp (EVar "checkType") (EApp (EVar "writtenLoc") (EVar "site"))) (EVar "env")) (EVar "t")))
(DTypeSig false "checkInterfaceDecl" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkInterfaceDecl" ((PVar "env") (PVar "name") (PVar "typarams") (PVar "supers") (PVar "methods")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkSuper") (EVar "env")) (EVar "name")) (EVar "typarams"))) (EVar "supers")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkIfaceMethod") (EVar "env"))) (EVar "methods"))))
(DTypeSig false "checkSuper" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkSuper" ((PVar "env") (PVar "name") (PVar "typarams") (PRec "Super" ((rf "superHead" (PVar "iface")) (rf "superParams" (PVar "params")) (rf "superLoc" (PVar "loc"))) true)) (EBlock (DoLet false false (PVar "unbound") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "p")) (EVar "typarams"))))) (EApp (EVar "dedup") (EVar "params")))) (DoLet false false (PVar "headErrors") (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc"))))) (DoExpr (EBinOp "++" (EVar "headErrors") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "UnboundSuperVariable") (EVar "name")) (EVar "v")) (EVar "typarams")) (EVar "loc")))) (EVar "unbound"))))))
(DTypeSig false "checkIfaceMethod" (TyFun (TyCon "Env") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkIfaceMethod" ((PVar "env") (PCon "IfaceMethod" PWild (PVar "t") (PCon "None") (PVar "site"))) (EApp (EApp (EApp (EVar "checkType") (EVar "site")) (EVar "env")) (EVar "t")))
(DFunDef false "checkIfaceMethod" ((PVar "env") (PCon "IfaceMethod" PWild (PVar "t") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "site"))) (EBinOp "++" (EApp (EApp (EApp (EVar "checkType") (EVar "site")) (EVar "env")) (EVar "t")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkDefaultClause") (EVar "env"))) (EVar "clauses"))))
(DTypeSig false "checkDefaultClause" (TyFun (TyCon "Env") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkDefaultClause" ((PVar "env") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "checkClauseBody") (EVar "env")) (EVar "pats")) (EVar "body")))
(DTypeSig false "checkClauseBody" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkClauseBody" ((PVar "env") (PVar "pats") (PVar "body")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EApp (EVar "firstExprLoc") (EVar "body"))) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "None")) (EVar "env")) (EApp (EVar "mkScope") (EApp (EVar "patsBindings") (EVar "pats")))) (EVar "body"))))
(DTypeSig false "checkImplDecl" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ResError")))))))))
(DFunDef false "checkImplDecl" ((PVar "env") (PVar "iface") (PVar "loc") (PVar "tyargs") (PVar "reqs") (PVar "methods")) (EBlock (DoLet false false (PVar "ambiguous") (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc"))) (DoLet false false (PVar "membership") (EMatch (EVar "ambiguous") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "checkImplIface") (EVar "env")) (EVar "iface")) (EVar "loc")) (EVar "methods"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "headVars") (EApp (EApp (EDictApp "flatMap") (EVar "tyNames")) (EVar "tyargs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkTypeIn") (EListLit)) (EVar "loc")) (EVar "env"))) (EVar "tyargs")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkRequire") (EVar "env")) (EVar "iface")) (EVar "headVars"))) (EVar "reqs"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkImplMethod") (EVar "env"))) (EVar "methods"))) (EVar "membership")) (EVar "ambiguous")))))
(DTypeSig false "tyNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyNames" ((PVar "ty")) (EBinOp "++" (EApp (EApp (EVar "freeTyVars") (EListLit)) (EVar "ty")) (EApp (EVar "rowNames") (EVar "ty"))))
(DTypeSig false "rowNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rowNames" ((PCon "TyRow" PWild (PVar "tails") PWild)) (EVar "tails"))
(DFunDef false "rowNames" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EVar "authTermNames") (EVar "ps")))
(DFunDef false "rowNames" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "rowNames") (EVar "f")) (EApp (EVar "rowNames") (EVar "x"))))
(DFunDef false "rowNames" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "rowNames") (EVar "a")) (EApp (EVar "rowNames") (EVar "b"))))
(DFunDef false "rowNames" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "rowNames")) (EVar "ts")))
(DFunDef false "rowNames" ((PCon "TyEffect" PWild (PVar "tails") (PVar "t"))) (EBinOp "++" (EVar "tails") (EApp (EVar "rowNames") (EVar "t"))))
(DFunDef false "rowNames" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "rowNames") (EVar "t")))
(DFunDef false "rowNames" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "rowNames") (EVar "t")))
(DFunDef false "rowNames" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EBinOp "++" (EApp (EVar "authTermNames") (EVar "ps")) (EApp (EVar "rowNames") (EVar "t"))))
(DFunDef false "rowNames" ((POr (PCon "TyVar" PWild) (PRec "TyCon" () false))) (EListLit))
(DTypeSig false "checkRequire" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkRequire" ((PVar "env") (PVar "implIface") (PVar "headVars") (PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "tys")) (rf "requireLoc" (PVar "loc"))) false)) (EBinOp "++" (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc")) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "InsideType")) (EListLit)) (EVar "None")) (EVar "env"))) (EVar "tys"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "UnboundRequireVariable") (EVar "iface")) (EVar "implIface")) (EVar "v")) (EVar "loc")))) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeTyVars") (EVar "headVars"))) (EVar "tys"))))))
(DTypeSig false "checkImplMethod" (TyFun (TyCon "Env") (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkImplMethod" ((PVar "env") (PCon "ImplMethod" PWild (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "checkClauseBody") (EVar "env")) (EVar "pats")) (EVar "body")))
(DTypeSig false "checkImplIface" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkImplIface" ((PVar "env") (PVar "iface") (PVar "loc") (PVar "methods")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces"))) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc"))) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkMethodMember") (EVar "iface")) (EApp (EVar "nameTest") (EApp (EApp (EVar "ifaceMethodsOf") (EVar "iface")) (EFieldAccess (EVar "env") "ifaceMethods"))))) (EVar "methods")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkMethodMember" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkMethodMember" ((PVar "iface") (PVar "isKnown") (PCon "ImplMethod" (PVar "mname") PWild (PVar "body"))) (EIf (EApp (EVar "isKnown") (EVar "mname")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "MethodNotInInterface") (EVar "mname")) (EVar "iface")) (EApp (EVar "firstExprLoc") (EVar "body"))))))
