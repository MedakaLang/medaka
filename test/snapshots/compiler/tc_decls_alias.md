# META
source_lines=254
stages=DESUGAR,MARK
# SOURCE
-- tc_decls_alias: the expansion of a type alias in a written type, `Ty` to `Ty`: at the head of
-- a type (`expandAliasHeadTy`), along the arrows of a signature (`signatureSpine`) and at one
-- applied alias (`aliasExpansion`), with the substitution of its type, effect and authority
-- arguments.
--
-- Spec: EFFECTS section 6.4 (alias expansion invents no qualifier).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.

import types.tc_types.{ModuleCtx}
import types.tc_decl_envs.{AliasTable(..), AuthorityParams, Kind(..)}
import types.tc_mono.{tyAppSpine}
import types.tc_env.{aliasRow, tabNameLookup, tyTabKey}
import frontend.ast.{
  EffAtomTy(..), EffParamTy(..), TabKey, Ty(..), firstTyLoc, mapTyFull
}
import support.util.{isEmptyL, listLen, lookupAssoc, zipL}
import types.effect_rows.{EffLabel(..)}

-- Make an alias-NAMED arrow structurally visible, at the `Ty` (pre-`Mono`) level.
--
-- `type CFn = Int -> <> Int; extern cCall : CFn` declares the extern's `Ty` as a
-- bare `TyCon "CFn"`, so the SYNTACTIC walk over the extern's declared `Ty`
-- (`ffiDeclaredRow` today, a stamping walk when this was first written) fell
-- straight through its catch-all: the extern typed as a pure `Int -> Int` with no
-- `FFI` anywhere, and any caller could reach the foreign call invisibly.  With the
-- walk now READING rather than writing, the same blindness would silently EXEMPT
-- the declaration from the label rule — same hole, quieter.  That is not the
-- nullary residual below (there, no arrow exists at all); here the arrow exists
-- and the walk just could not see through the name.
--
-- This is a straight `Ty`-level MIRROR of `fromAstTypeE`'s `TyCon` arm and
-- `fromAstTypeApp` — same two `Some` branches, same `_ => unchanged` fallback —
-- with one deliberate difference: NO arity diagnostic.  An unapplied parameterized
-- alias or an arity mismatch falls through unchanged here, because the real
-- `T-ALIAS-ARITY` error already fires once from the `fromAstTypeE` conversion that
-- runs later on this same signature.  This helper's only job is to expose an arrow
-- that is genuinely there; duplicating error reporting is not its business.
--
-- No cycle guard: `rejectCyclicAliases` has already removed every cyclic entry
-- from `aliasTableRef` before `userExternSchemes` is ever reached, so the
-- recursion terminates on the surviving table.
export
expandAliasHeadTy : ModuleCtx -> Ty -> Ty
expandAliasHeadTy mctx ty =
  expandAliasHeadTyAt
    (aliasParamLabels mctx)
    mctx.mcCells.aliasTableRef.value
    ty

-- The label of each `Authority` parameter of the alias [key] names, from the
-- kinds its declaration gives [params].
export
aliasParamLabels : ModuleCtx -> TabKey -> List String -> AuthorityParams
aliasParamLabels mctx key params =
  match tabNameLookup mctx.mcCells.dataParamNameIndexRef.value key
    Some kinds => flatMap authorityKindLabel (zipL params kinds)
    None => []

authorityKindLabel : (String, Kind) -> AuthorityParams
authorityKindLabel (p, KAuth l pattern) = [(p, (l, pattern))]
authorityKindLabel _ = []

-- The explicit-table form is the carrier seam for post-typecheck consumers.  The
-- live declaration checks in `tc_foreign` call `expandAliasHeadTy`, whose table is the
-- current module's `ModuleCells.mcCells.aliasTableRef`; the emitter-side FFI index calls this
-- same function body with stage K's module-scoped alias projection.  Keeping the
-- table as an argument here means lowering does not grow a second alias expander
-- (or a third alias registry) merely because it runs after the per-module Ref has
-- been reset.  It expands the head position only; an impl head's alias normal form,
-- arguments included, is `tyAliasNormalForm`'s.  A table alone names no
-- parameter's label, and these consumers read a type's heads and row, never a
-- qualifier's domain.
export
expandAliasHeadTyWith : AliasTable -> Ty -> Ty
expandAliasHeadTyWith = expandAliasHeadTyAt (_ _ => [])

-- [labelsOf] gives the label of each `Authority` parameter of an alias, by its
-- key and parameters (`aliasExpansion`).
expandAliasHeadTyAt : (TabKey -> List String -> AuthorityParams) ->
  AliasTable ->
  Ty ->
  Ty
expandAliasHeadTyAt labelsOf aliases ty = go ty
  where
    go (t@(TyCon { tyConName = n, tyConOrigin = o })) =
      match aliasRow aliases (tyTabKey o n)
        Some (params, rhs) if listLen params == 0 => go rhs
        _ => t
    go (t@(TyApp _ _)) = match tyAppSpine t
      (TyCon { tyConName = n, tyConOrigin = o }, args) =>
        let key = tyTabKey o n
        match aliasRow aliases key
          Some (params, rhs) if listLen params == listLen args =>
            go (aliasExpansion (labelsOf key params) (zipL params args) rhs)
          _ => t
      _ => t
    go (t@(TyVar _ | TyFun _ _ | TyTuple _ | TyEffect _ _ _ | TyConstrained _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _)) =
      t

-- A written signature with its arrow spine exposed: an alias written where the
-- signature, or the result of one of its arrows, stands is replaced by its
-- expansion when that is itself an arrow, so every argument the signature
-- takes is an arrow of the type returned.  A binder is an argument's name, and
-- an alias means its expansion wherever a type is written, so the walks that
-- read a signature's binders read this form: `f : Reader` over `type Reader =
-- (path : String) -> <FileRead path> String` binds `path` as the written-out
-- signature does.  Arguments and non-arrow results stay as written; the
-- conversion expands those in their own scope.
export
signatureSpine : ModuleCtx -> Ty -> Ty
signatureSpine mctx ty =
  signatureSpineIn mctx mctx.mcCells.aliasTableRef.value ty

-- `signatureSpine` through the aliases of [aliases] alone.
export
signatureSpineIn : ModuleCtx -> AliasTable -> Ty -> Ty
signatureSpineIn mctx aliases ty =
  if isEmptyL aliases.atRows then
    ty
  else
    signatureSpineWith (expandAliasHeadTyAt (aliasParamLabels mctx) aliases) ty

-- [expand] is the expansion of an alias at the head of a type.
signatureSpineWith : (Ty -> Ty) -> Ty -> Ty
signatureSpineWith expand (TyFun a b) = TyFun a (signatureSpineWith expand b)
signatureSpineWith expand (TyConstrained cs t) =
  TyConstrained cs (signatureSpineWith expand t)
signatureSpineWith expand (TyEffect es tails t) =
  TyEffect es tails (signatureSpineWith expand t)
signatureSpineWith expand (t@(TyCon {} | TyApp _ _)) = match expand t
  expanded@(TyFun _ _ | TyEffect _ _ _ | TyConstrained _ _) =>
    signatureSpineWith expand expanded
  _ => t
signatureSpineWith _ (t@(TyVar _ | TyTuple _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _)) =
  t

-- substitute interface-typaram NAMES → impl type PATTERNS inside a declared Ty.
--
-- The `TyCon` arm preserves the matched node and clears only the span:
-- rebuilding it from its name alone would silently destroy the `tyConOrigin`
-- identity resolve already acquired, and re-stamping here is not an option
-- because this function does not know an identity and would be guessing one.
--
-- The span clear is deliberate and must STAY: a substituted head is no longer
-- at the source position the interface's declared type named it at, and the
-- located-diagnostic paths downstream would otherwise squiggle the interface
-- declaration for an error in the impl.  Preserving `tyConLoc` here is NOT a
-- byte-identical change; preserving `tyConOrigin` is.
substTyVars : List (String, Ty) -> Ty -> Ty
substTyVars sub (TyVar n) = optionOr (TyVar n) (lookupAssoc n sub)
substTyVars _ (t@(TyCon {})) = TyCon { t | tyConLoc = None }
substTyVars sub (TyApp a b) = TyApp (substTyVars sub a) (substTyVars sub b)
substTyVars sub (TyFun a b) = TyFun (substTyVars sub a) (substTyVars sub b)
substTyVars sub (TyTuple ts) = TyTuple (map (substTyVars sub) ts)
substTyVars sub (TyEffect es eff t) = TyEffect es eff (substTyVars sub t)
substTyVars sub (TyConstrained cs t) = TyConstrained cs (substTyVars sub t)
-- No wrapped type to recurse into, and (like `TyEffect`'s `eff` above,
-- untouched by this substitution) a row's tail var is never one of `sub`'s
-- ordinary type-var names — a bare row atom substitutes to itself.
substTyVars _ (TyRow es eff l) = TyRow es eff l
substTyVars _ (TyAuth p l) = TyAuth p l
substTyVars sub (TyNamed n t d) = TyNamed n (substTyVars sub t) d
substTyVars sub (TyQual t ns l) = TyQual (substTyVars sub t) ns l

-- An alias's right-hand side [rhs] with its arguments [sub] in place: what the
-- occurrence denotes, as one written type.  A type parameter occurs as a `TyVar`
-- (`substTyVars`); an `Effect` parameter also occurs as a row tail
-- (`<Stdout | e>`), where the written argument row is spliced in: its atoms join
-- the row's and its tails replace the parameter's name, as `fromAstTypeApp`
-- binds it.  Tails go first, so a tail name inside an argument that
-- `substTyVars` then inserts is the caller's, never read as a parameter.
--
-- An `Authority` parameter occurs as a name in an atom (`<FileRead p>`), a join
-- (`Handle ("a/*" | p)`), an axis or a qualifier (`String @p`).  Each is the
-- argument read as the parameter's own slot reads it, which `EPArg` says and the
-- elaboration does (`authArgOf`), so an alias means the same here as where its
-- parameter is bound to a cell (`aliasArgScope`).
export
aliasExpansion : AuthorityParams -> List (String, Ty) -> Ty -> Ty
aliasExpansion auths sub rhs =
  substTyVars
    (map (given => (fst given, typeArgumentAt auths given)) sub)
    (fst (mapTyFull (argumentsAt auths sub) rhs))

-- [ty]'s own row, qualifier or authority term with the arguments in place, and a
-- named argument that has the name of an `Authority` parameter bounded by what the
-- parameter was given, as the parameter's cell bounds one in the scope reading.  It
-- keeps no name, which would bind a name the alias's own argument writes.
argumentsAt : AuthorityParams -> List (String, Ty) -> Ty -> (Ty, Bool)
argumentsAt auths sub ty = match substRowTailsAt auths sub ty
  (TyNamed n t domain, _) => match argumentAt auths sub n
    Some term => (TyQual t [term] (firstTyLoc t), True)
    None => (TyNamed n t domain, False)
  other => other

export
substRowTailsAt : AuthorityParams -> List (String, Ty) -> Ty -> (Ty, Bool)
substRowTailsAt auths sub (TyEffect atoms tails t) =
  let (extra, tails2) = spliceRowTails sub tails
  (TyEffect (map (atomAt auths sub) atoms ++ extra) tails2 t, True)
substRowTailsAt auths sub (TyRow atoms tails l) =
  let (extra, tails2) = spliceRowTails sub tails
  (TyRow (map (atomAt auths sub) atoms ++ extra) tails2 l, True)
substRowTailsAt auths sub (TyQual t terms l) =
  (TyQual t (map (termAt auths sub) terms) l, True)
substRowTailsAt auths sub (TyAuth terms l) =
  (TyAuth (map (termAt auths sub) terms) l, True)
substRowTailsAt _ _ t = (t, False)

atomAt : AuthorityParams -> List (String, Ty) -> EffAtomTy -> EffAtomTy
atomAt auths sub atom = { atom | eatParam = termAt auths sub atom.eatParam }

termAt : AuthorityParams -> List (String, Ty) -> EffParamTy -> EffParamTy
termAt auths sub term0 = go term0
  where
    go (EPName n) = optionOrElse (_ => EPName n) (argumentAt auths sub n)
    go (EPProduct axes) = EPProduct (map ((axis, t) => (axis, go t)) axes)
    go (t@(EPTop | EPLit _ | EPSet _ | EPIn _ _ _ | EPArg _ _ _ _)) = t

-- The argument given the `Authority` parameter [n], as the term that stands for it.
argumentAt : AuthorityParams -> List (String, Ty) -> String -> Option EffParamTy
argumentAt auths sub n = do
  (EffLabel l o, pattern) <- lookupAssoc n auths
  arg <- lookupAssoc n sub
  Some (EPArg l o pattern arg)

-- The argument given the parameter [n] where the right-hand side writes the
-- parameter as a type's argument.  A name there is a name in the slot it fills,
-- which an impl's head may write and a term it may not; a pattern parameter's
-- keeps its range beside it.
typeArgumentAt : AuthorityParams -> (String, Ty) -> Ty
typeArgumentAt auths (n, arg) = match (lookupAssoc n auths, arg)
  (None, _) => arg
  (Some (_, False), TyVar _) => arg
  (Some (EffLabel l o, pattern), _) =>
    TyAuth [EPArg l o pattern arg] (firstTyLoc arg)

-- A row argument is written bare (`T <Net>`), in the degenerate wrapped
-- spelling (`T (<Net> Unit)`), or as a signature's own row name (`T e2`).
-- Anything else is ill-kinded, diagnosed where the signature elaborates, and
-- keeps the parameter's name.
spliceRowTails : List (String, Ty) ->
  List String ->
  (List EffAtomTy, List String)
spliceRowTails _ [] = ([], [])
spliceRowTails sub (n :: rest) =
  let (atoms, names) = spliceRowTails sub rest
  match lookupAssoc n sub
    Some (TyRow written tails _) => (written ++ atoms, tails ++ names)
    Some (TyEffect written tails _) => (written ++ atoms, tails ++ names)
    Some (TyVar v) => (atoms, v :: names)
    _ => (atoms, n :: names)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" true) (mem "AuthorityParams" false) (mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "tabNameLookup" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "TabKey" false) (mem "Ty" true) (mem "firstTyLoc" false) (mem "mapTyFull" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true))))
(DTypeSig true "expandAliasHeadTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTy" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig true "aliasParamLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "AuthorityParams")))))
(DFunDef false "aliasParamLabels" ((PVar "mctx") (PVar "key") (PVar "params")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "flatMap") (EVar "authorityKindLabel")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "kinds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "authorityKindLabel" (TyFun (TyTuple (TyCon "String") (TyCon "Kind")) (TyCon "AuthorityParams")))
(DFunDef false "authorityKindLabel" ((PTuple (PVar "p") (PCon "KAuth" (PVar "l") (PVar "pattern")))) (EListLit (ETuple (EVar "p") (ETuple (EVar "l") (EVar "pattern")))))
(DFunDef false "authorityKindLabel" (PWild) (EListLit))
(DTypeSig true "expandAliasHeadTyWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTyWith" () (EApp (EVar "expandAliasHeadTyAt") (ELam (PWild PWild) (EListLit))))
(DTypeSig false "expandAliasHeadTyAt" (TyFun (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "AuthorityParams"))) (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "expandAliasHeadTyAt" ((PVar "labelsOf") (PVar "aliases") (PVar "ty")) (ELetGroup ((lgb "go" (clause ((PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EApp (EVar "go") (EVar "rhs"))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "aliasExpansion") (EApp (EApp (EVar "labelsOf") (EVar "key")) (EVar "params"))) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "rhs")))) (arm PWild () (EVar "t")))))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "ty"))))
(DTypeSig true "signatureSpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpine" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "signatureSpineIn") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig true "signatureSpineIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "signatureSpineIn" ((PVar "mctx") (PVar "aliases") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "aliases") "atRows")) (EVar "ty") (EApp (EApp (EVar "signatureSpineWith") (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EVar "aliases"))) (EVar "ty"))))
(DTypeSig false "signatureSpineWith" (TyFun (TyFun (TyCon "Ty") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EVar "a")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "b"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyEffect" (PVar "es") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tails")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PAs "t" (POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild)))) (EMatch (EApp (EVar "expand") (EVar "t")) (arm (PAs "expanded" (POr (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild))) () (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "expanded"))) (arm PWild () (EVar "t"))))
(DFunDef false "signatureSpineWith" (PWild (PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t"))
(DTypeSig false "substTyVars" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "optionOr") (EApp (EVar "TyVar") (EVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))))
(DFunDef false "substTyVars" (PWild (PAs "t" (PRec "TyCon" () false))) (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConLoc" (EVar "None")))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyApp") (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EVar "map") (EApp (EVar "substTyVars") (EVar "sub"))) (EVar "ts"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyEffect" (PVar "es") (PVar "eff") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "eff")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))))
(DFunDef false "substTyVars" (PWild (PCon "TyRow" (PVar "es") (PVar "eff") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "eff")) (EVar "l")))
(DFunDef false "substTyVars" (PWild (PCon "TyAuth" (PVar "p") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "l")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))) (EVar "d")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))) (EVar "ns")) (EVar "l")))
(DTypeSig true "aliasExpansion" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "aliasExpansion" ((PVar "auths") (PVar "sub") (PVar "rhs")) (EApp (EApp (EVar "substTyVars") (EApp (EApp (EVar "map") (ELam ((PVar "given")) (ETuple (EApp (EVar "fst") (EVar "given")) (EApp (EApp (EVar "typeArgumentAt") (EVar "auths")) (EVar "given"))))) (EVar "sub"))) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (EApp (EApp (EVar "argumentsAt") (EVar "auths")) (EVar "sub"))) (EVar "rhs")))))
(DTypeSig false "argumentsAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "argumentsAt" ((PVar "auths") (PVar "sub") (PVar "ty")) (EMatch (EApp (EApp (EApp (EVar "substRowTailsAt") (EVar "auths")) (EVar "sub")) (EVar "ty")) (arm (PTuple (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "domain")) PWild) () (EMatch (EApp (EApp (EApp (EVar "argumentAt") (EVar "auths")) (EVar "sub")) (EVar "n")) (arm (PCon "Some" (PVar "term")) () (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EListLit (EVar "term"))) (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "True"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "domain")) (EVar "False"))))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig true "substRowTailsAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "atomAt") (EVar "auths")) (EVar "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "t")) (EVar "True")))))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "atomAt") (EVar "auths")) (EVar "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "l")) (EVar "True")))))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "termAt") (EVar "auths")) (EVar "sub"))) (EVar "terms"))) (EVar "l")) (EVar "True")))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EApp (EApp (EVar "map") (EApp (EApp (EVar "termAt") (EVar "auths")) (EVar "sub"))) (EVar "terms"))) (EVar "l")) (EVar "True")))
(DFunDef false "substRowTailsAt" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig false "atomAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffAtomTy") (TyCon "EffAtomTy")))))
(DFunDef false "atomAt" ((PVar "auths") (PVar "sub") (PVar "atom")) (ERecordUpdate (EVar "atom") ((fa "eatParam" (EApp (EApp (EApp (EVar "termAt") (EVar "auths")) (EVar "sub")) (EFieldAccess (EVar "atom") "eatParam"))))))
(DTypeSig false "termAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))))
(DFunDef false "termAt" ((PVar "auths") (PVar "sub") (PVar "term0")) (ELetGroup ((lgb "go" (clause ((PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "EPName") (EVar "n")))) (EApp (EApp (EApp (EVar "argumentAt") (EVar "auths")) (EVar "sub")) (EVar "n")))) (clause ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "axis") (PVar "t"))) (ETuple (EVar "axis") (EApp (EVar "go") (EVar "t"))))) (EVar "axes")))) (clause ((PAs "t" (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild) (PCon "EPArg" PWild PWild PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "term0"))))
(DTypeSig false "argumentAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffParamTy"))))))
(DFunDef false "argumentAt" ((PVar "auths") (PVar "sub") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "auths"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PCon "EffLabel" (PVar "l") (PVar "o")) (PVar "pattern")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))) (ELam ((PVar "arg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "EPArg") (EVar "l")) (EVar "o")) (EVar "pattern")) (EVar "arg"))))))))))
(DTypeSig false "typeArgumentAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyTuple (TyCon "String") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "typeArgumentAt" ((PVar "auths") (PTuple (PVar "n") (PVar "arg"))) (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "auths")) (EVar "arg")) (arm (PTuple (PCon "None") PWild) () (EVar "arg")) (arm (PTuple (PCon "Some" (PTuple PWild (PCon "False"))) (PCon "TyVar" PWild)) () (EVar "arg")) (arm (PTuple (PCon "Some" (PTuple (PCon "EffLabel" (PVar "l") (PVar "o")) (PVar "pattern"))) PWild) () (EApp (EApp (EVar "TyAuth") (EListLit (EApp (EApp (EApp (EApp (EVar "EPArg") (EVar "l")) (EVar "o")) (EVar "pattern")) (EVar "arg")))) (EApp (EVar "firstTyLoc") (EVar "arg"))))))
(DTypeSig false "spliceRowTails" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceRowTails" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spliceRowTails" ((PVar "sub") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "names")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub")) (arm (PCon "Some" (PCon "TyRow" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyEffect" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyVar" (PVar "v"))) () (ETuple (EVar "atoms") (EBinOp "::" (EVar "v") (EVar "names")))) (arm PWild () (ETuple (EVar "atoms") (EBinOp "::" (EVar "n") (EVar "names"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" true) (mem "AuthorityParams" false) (mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "tabNameLookup" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "TabKey" false) (mem "Ty" true) (mem "firstTyLoc" false) (mem "mapTyFull" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true))))
(DTypeSig true "expandAliasHeadTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTy" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig true "aliasParamLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "AuthorityParams")))))
(DFunDef false "aliasParamLabels" ((PVar "mctx") (PVar "key") (PVar "params")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EDictApp "flatMap") (EVar "authorityKindLabel")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "kinds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "authorityKindLabel" (TyFun (TyTuple (TyCon "String") (TyCon "Kind")) (TyCon "AuthorityParams")))
(DFunDef false "authorityKindLabel" ((PTuple (PVar "p") (PCon "KAuth" (PVar "l") (PVar "pattern")))) (EListLit (ETuple (EVar "p") (ETuple (EVar "l") (EVar "pattern")))))
(DFunDef false "authorityKindLabel" (PWild) (EListLit))
(DTypeSig true "expandAliasHeadTyWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTyWith" () (EApp (EVar "expandAliasHeadTyAt") (ELam (PWild PWild) (EListLit))))
(DTypeSig false "expandAliasHeadTyAt" (TyFun (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "AuthorityParams"))) (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "expandAliasHeadTyAt" ((PVar "labelsOf") (PVar "aliases") (PVar "ty")) (ELetGroup ((lgb "go" (clause ((PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EApp (EVar "go") (EVar "rhs"))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "aliasExpansion") (EApp (EApp (EVar "labelsOf") (EVar "key")) (EVar "params"))) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "rhs")))) (arm PWild () (EVar "t")))))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "ty"))))
(DTypeSig true "signatureSpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpine" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "signatureSpineIn") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig true "signatureSpineIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "signatureSpineIn" ((PVar "mctx") (PVar "aliases") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "aliases") "atRows")) (EVar "ty") (EApp (EApp (EVar "signatureSpineWith") (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EVar "aliases"))) (EVar "ty"))))
(DTypeSig false "signatureSpineWith" (TyFun (TyFun (TyCon "Ty") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EVar "a")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "b"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyEffect" (PVar "es") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tails")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PAs "t" (POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild)))) (EMatch (EApp (EVar "expand") (EVar "t")) (arm (PAs "expanded" (POr (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild))) () (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "expanded"))) (arm PWild () (EVar "t"))))
(DFunDef false "signatureSpineWith" (PWild (PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t"))
(DTypeSig false "substTyVars" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "optionOr") (EApp (EVar "TyVar") (EVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))))
(DFunDef false "substTyVars" (PWild (PAs "t" (PRec "TyCon" () false))) (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConLoc" (EVar "None")))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyApp") (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "substTyVars") (EMethodRef "sub"))) (EVar "ts"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyEffect" (PVar "es") (PVar "eff") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "eff")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))))
(DFunDef false "substTyVars" (PWild (PCon "TyRow" (PVar "es") (PVar "eff") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "eff")) (EVar "l")))
(DFunDef false "substTyVars" (PWild (PCon "TyAuth" (PVar "p") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "l")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))) (EVar "d")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))) (EVar "ns")) (EVar "l")))
(DTypeSig true "aliasExpansion" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "aliasExpansion" ((PVar "auths") (PVar "sub") (PVar "rhs")) (EApp (EApp (EVar "substTyVars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "given")) (ETuple (EApp (EVar "fst") (EVar "given")) (EApp (EApp (EVar "typeArgumentAt") (EVar "auths")) (EVar "given"))))) (EMethodRef "sub"))) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (EApp (EApp (EVar "argumentsAt") (EVar "auths")) (EMethodRef "sub"))) (EVar "rhs")))))
(DTypeSig false "argumentsAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "argumentsAt" ((PVar "auths") (PVar "sub") (PVar "ty")) (EMatch (EApp (EApp (EApp (EVar "substRowTailsAt") (EVar "auths")) (EMethodRef "sub")) (EVar "ty")) (arm (PTuple (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "domain")) PWild) () (EMatch (EApp (EApp (EApp (EVar "argumentAt") (EVar "auths")) (EMethodRef "sub")) (EVar "n")) (arm (PCon "Some" (PVar "term")) () (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EListLit (EVar "term"))) (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "True"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "domain")) (EVar "False"))))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig true "substRowTailsAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "atomAt") (EVar "auths")) (EMethodRef "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "t")) (EVar "True")))))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "atomAt") (EVar "auths")) (EMethodRef "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "l")) (EVar "True")))))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "termAt") (EVar "auths")) (EMethodRef "sub"))) (EVar "terms"))) (EVar "l")) (EVar "True")))
(DFunDef false "substRowTailsAt" ((PVar "auths") (PVar "sub") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "termAt") (EVar "auths")) (EMethodRef "sub"))) (EVar "terms"))) (EVar "l")) (EVar "True")))
(DFunDef false "substRowTailsAt" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig false "atomAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffAtomTy") (TyCon "EffAtomTy")))))
(DFunDef false "atomAt" ((PVar "auths") (PVar "sub") (PVar "atom")) (ERecordUpdate (EVar "atom") ((fa "eatParam" (EApp (EApp (EApp (EVar "termAt") (EVar "auths")) (EMethodRef "sub")) (EFieldAccess (EVar "atom") "eatParam"))))))
(DTypeSig false "termAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))))
(DFunDef false "termAt" ((PVar "auths") (PVar "sub") (PVar "term0")) (ELetGroup ((lgb "go" (clause ((PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "EPName") (EVar "n")))) (EApp (EApp (EApp (EVar "argumentAt") (EVar "auths")) (EMethodRef "sub")) (EVar "n")))) (clause ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "axis") (PVar "t"))) (ETuple (EVar "axis") (EApp (EVar "go") (EVar "t"))))) (EVar "axes")))) (clause ((PAs "t" (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild) (PCon "EPArg" PWild PWild PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "term0"))))
(DTypeSig false "argumentAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffParamTy"))))))
(DFunDef false "argumentAt" ((PVar "auths") (PVar "sub") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "auths"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PCon "EffLabel" (PVar "l") (PVar "o")) (PVar "pattern")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))) (ELam ((PVar "arg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "EPArg") (EVar "l")) (EVar "o")) (EVar "pattern")) (EVar "arg"))))))))))
(DTypeSig false "typeArgumentAt" (TyFun (TyCon "AuthorityParams") (TyFun (TyTuple (TyCon "String") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "typeArgumentAt" ((PVar "auths") (PTuple (PVar "n") (PVar "arg"))) (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "auths")) (EVar "arg")) (arm (PTuple (PCon "None") PWild) () (EVar "arg")) (arm (PTuple (PCon "Some" (PTuple PWild (PCon "False"))) (PCon "TyVar" PWild)) () (EVar "arg")) (arm (PTuple (PCon "Some" (PTuple (PCon "EffLabel" (PVar "l") (PVar "o")) (PVar "pattern"))) PWild) () (EApp (EApp (EVar "TyAuth") (EListLit (EApp (EApp (EApp (EApp (EVar "EPArg") (EVar "l")) (EVar "o")) (EVar "pattern")) (EVar "arg")))) (EApp (EVar "firstTyLoc") (EVar "arg"))))))
(DTypeSig false "spliceRowTails" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceRowTails" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spliceRowTails" ((PVar "sub") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "names")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub")) (arm (PCon "Some" (PCon "TyRow" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyEffect" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyVar" (PVar "v"))) () (ETuple (EVar "atoms") (EBinOp "::" (EVar "v") (EVar "names")))) (arm PWild () (ETuple (EVar "atoms") (EBinOp "::" (EVar "n") (EVar "names"))))))))
