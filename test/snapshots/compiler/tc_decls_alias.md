# META
source_lines=397
stages=DESUGAR,MARK
# SOURCE
-- tc_decls_alias: the expansion of a type alias in a written type, `Ty` to `Ty`: at the head of
-- a type (`expandAliasHeadTy`), along the arrows of a signature (`signatureSpine`) and at one
-- applied alias (`aliasExpansion`), with the substitution of its type, effect and authority
-- arguments, and the refusal of an authority parameter the substitution could not place
-- (`refuseUnplacedParams`).
--
-- Spec: EFFECTS section 6.4 (alias expansion invents no qualifier).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.

import types.tc_diag_text.{
  nameNotAuthorityMsg, unplacedParam, unplacedParamProblem
}
import types.tc_types.{ModuleCtx}
import types.tc_diag.{pushTypeErrorOncePerSite}
import types.tc_decl_envs.{AliasTable(..), Kind(..)}
import types.tc_mono.{tyAppSpine}
import types.tc_env.{aliasRow, tabNameLookup, tyTabKey}
import frontend.ast.{
  Constraint(..), EffAtomTy(..), EffParamTy(..), Loc, TabKey, Ty(..),
  TyConOrigin, firstTyLoc, mapTyFull, orElseLoc
}
import list.{filterMap}
import support.diag_codes.{DiagCode(..)}
import support.util.{allList, isEmptyL, isNonEmptyL, listLen, lookupAssoc, zipL}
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
aliasParamLabels : ModuleCtx -> TabKey -> List String -> List (String, EffLabel)
aliasParamLabels mctx key params =
  match tabNameLookup mctx.mcCells.dataParamNameIndexRef.value key
    Some kinds => flatMap authorityKindLabel (zipL params kinds)
    None => []

authorityKindLabel : (String, Kind) -> List (String, EffLabel)
authorityKindLabel (p, KAuth l False) = [(p, l)]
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
-- key and parameters (`substAliasArgs`).
expandAliasHeadTyAt : (TabKey -> List String -> List (String, EffLabel)) ->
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
            go (substAliasArgs (labelsOf key params) (zipL params args) rhs)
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

-- An alias's arguments substituted into its right-hand side.  A type parameter
-- occurs as a `TyVar` (`substTyVars`); an `Effect` parameter also occurs as a
-- row tail (`<Stdout | e>`), where the written argument row is spliced in: its
-- atoms join the row's and its tails replace the parameter's name, as
-- `fromAstTypeApp` binds it.  Tails go first, so a tail name inside an argument
-- that `substTyVars` then inserts is the caller's, never read as a parameter.
--
-- An `Authority` parameter occurs as a name in an atom (`<FileRead p>`), a
-- join (`Handle ("a/*" | p)`) or a qualifier (`String @p`).  `fromAstTypeApp`
-- binds it to a cell of its label's domain, and what is substituted here must
-- mean what that cell means, so only the parameters in [labels] are, each
-- with its label, and a parameter whose place cannot say the same keeps its
-- name, which the type's elaboration then refuses:
--   * an argument is a name of the signature's or written terms; any other
--     form is the kind error `authArgOf` reports, and is left to it;
--   * an atom and a join say which label their terms are read in.  A
--     qualifier does not: its literals are read in the domain of the cell it
--     names, so with the parameter gone each is written at the parameter's
--     label, the right-hand side's own included, and a qualifier that would
--     hold a name, a set, axes or `*` keeps the parameter.
-- A pattern parameter (`Authority L*`) is not in [labels]: its argument is
-- held to patterns where the cell is bound, which nothing here checks.
substAliasArgs : List (String, EffLabel) -> List (String, Ty) -> Ty -> Ty
substAliasArgs labels sub rhs =
  substTyVars sub (fst (mapTyFull (substRowTailsAt labels sub) rhs))

export
substRowTailsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  Ty ->
  (Ty, Bool)
substRowTailsAt labels sub (TyEffect atoms tails t) =
  let (extra, tails2) = spliceRowTails sub tails
  (TyEffect (flatMap (atomsAt labels sub) atoms ++ extra) tails2 t, False)
substRowTailsAt labels sub (TyRow atoms tails l) =
  let (extra, tails2) = spliceRowTails sub tails
  (TyRow (flatMap (atomsAt labels sub) atoms ++ extra) tails2 l, False)
substRowTailsAt labels sub (TyQual t terms l) =
  (TyQual t (qualifierTermsAt labels sub terms) l, False)
substRowTailsAt labels sub (TyAuth terms l) =
  (TyAuth (flatMap (authorityTermsAt labels sub) terms) l, False)
substRowTailsAt _ _ t = (t, False)

-- The right-hand side [rhs] of the alias [alias] with its arguments [sub] in
-- place (`substAliasArgs`).  Each `Authority` parameter ([auths], with its
-- label and whether it is a pattern parameter) is first renamed to a name no
-- binder can have (`unplacedParam`): one the substitution does not place is
-- then refused where the type elaborates, and is never taken for a binder of
-- the signature the alias is written in.  A pattern parameter is given no
-- argument, so it is not placed anywhere, a type argument included.
export
aliasExpansion : String ->
  List (String, (EffLabel, Bool)) ->
  List (String, Ty) ->
  Ty ->
  Ty
aliasExpansion alias auths sub rhs =
  let apart = map (fst >> (p => (p, unplacedParam alias p))) auths
  let renamed p = optionOr p (lookupAssoc p apart)
  let placeable =
    flatMap ((p, (l, pat)) => if pat then [] else [(renamed p, l)]) auths
  let given =
    flatMap
      ((p, arg) => match lookupAssoc p auths
        Some (_, True) => []
        _ => [(renamed p, arg)])
      sub
  substAliasArgs placeable given (renameAuthorityNames apart rhs)

-- Whether [atom] holds a parameter of an alias the expansion did not place.
-- What is wrong with it is the argument, so it is reported where the alias is
-- used and not at the alias.
export
atomUnplaced : EffAtomTy -> Bool
atomUnplaced atom = isNonEmptyL (unplacedTerm None atom.eatParam)

-- [ty] with each authority name of [names] renamed, wherever a parameter of
-- an alias can be named: an atom, a qualifier, a join, an axis of any of
-- them, and a type argument.
renameAuthorityNames : List (String, String) -> Ty -> Ty
renameAuthorityNames names ty = fst (mapTyFull (t => (renamedAt t, False)) ty)
  where
    renamedAt (TyEffect atoms tails t) = TyEffect (map atom atoms) tails t
    renamedAt (TyRow atoms tails l) = TyRow (map atom atoms) tails l
    renamedAt (TyQual t terms l) = TyQual t (map term terms) l
    renamedAt (TyAuth terms l) = TyAuth (map term terms) l
    renamedAt (TyVar n) = TyVar (name n)
    renamedAt t = t
    atom a = { a | eatParam = term a.eatParam }
    term (EPName n) = EPName (name n)
    term (EPProduct axes) = EPProduct (map ((axis, t) => (axis, term t)) axes)
    term (t@(EPTop | EPLit _ | EPSet _ | EPIn _ _ _)) = t
    name n = optionOr n (lookupAssoc n names)

-- An atom at each term its parameter stands for: one atom, or one for each
-- term of a joined argument, which a row reads as their join.
atomsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  EffAtomTy ->
  List EffAtomTy
atomsAt labels sub atom =
  map
    (term => { atom | eatParam = term })
    (authorityTermsAt labels sub atom.eatParam)

-- The terms an authority term stands for once the alias's arguments are in
-- place: those of the argument a parameter of [labels] was given, else itself.
authorityTermsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  EffParamTy ->
  List EffParamTy
authorityTermsAt labels sub (EPName n) = match (
  lookupAssoc n labels,
  lookupAssoc n sub,
)
  (Some _, Some (TyAuth terms _)) => terms
  (Some _, Some (TyVar v)) => [EPName v]
  _ => [EPName n]
authorityTermsAt _ _ term = [term]

-- A qualifier's terms with its parameters' arguments in place, when every
-- term is then a literal: each at the label of the parameter it came from,
-- and the qualifier's own at the label of the first parameter it names.
qualifierTermsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  List EffParamTy ->
  List EffParamTy
qualifierTermsAt labels sub terms =
  let placed = flatMap (labelledTermsAt labels sub) terms
  match filterMap (parameterLabel labels) terms
    (EffLabel l o) :: _ if allList isLiteralTerm placed =>
      map (labelledAt l o) placed
    _ => terms

labelledTermsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  EffParamTy ->
  List EffParamTy
labelledTermsAt labels sub term = match parameterLabel labels term
  Some (EffLabel l o) => map (labelledAt l o) (authorityTermsAt labels sub term)
  None => [term]

parameterLabel : List (String, EffLabel) -> EffParamTy -> Option EffLabel
parameterLabel labels (EPName n) = lookupAssoc n labels
parameterLabel _ _ = None

labelledAt : String -> TyConOrigin -> EffParamTy -> EffParamTy
labelledAt l o (EPLit s) = EPIn l o s
labelledAt _ _ term = term

isLiteralTerm : EffParamTy -> Bool
isLiteralTerm (EPLit _ | EPIn _ _ _) = True
isLiteralTerm _ = False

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

-- An impl's head, a `requires` and a method's own context are read with
-- their aliases expanded, and a parameter of an alias the expansion could not
-- place (`aliasExpansion`) is refused here, where the alias is written,
-- wherever in the type it was left: a head is matched by its shape and a
-- context is discharged at a use, so neither elaborates the name where it
-- stands.  The rest of a method's type does, and refuses it there.
export
refuseUnplacedParams : ModuleCtx -> Ty -> Unit
refuseUnplacedParams mctx ty =
  each
    ((n, loc) =>
      pushTypeErrorOncePerSite
        mctx
        TAuthorityKind
        (orElseLoc loc (firstTyLoc ty))
        (nameNotAuthorityMsg n))
    (unplacedIn None ty)

-- Each such parameter [ty] names, with the nearest span around it: an atom
-- keeps the alias declaration's span, so one in a row is placed at the type
-- the row is on.
unplacedIn : Option Loc -> Ty -> List (String, Option Loc)
unplacedIn at (TyVar n) = unplacedName at n
unplacedIn _ (TyCon {}) = []
unplacedIn at (TyApp a b) =
  let here = orElseLoc (firstTyLoc a) at
  unplacedIn here a ++ unplacedIn here b
unplacedIn at (TyFun a b) = unplacedIn at a ++ unplacedIn at b
unplacedIn at (TyTuple ts) = flatMap (unplacedIn at) ts
unplacedIn at (TyEffect atoms _ t) =
  flatMap (unplacedAtom (orElseLoc (firstTyLoc t) at)) atoms ++ unplacedIn at t
unplacedIn at (TyRow atoms _ l) = flatMap (unplacedAtom (orElseLoc l at)) atoms
unplacedIn at (TyAuth terms l) = flatMap (unplacedTerm (orElseLoc l at)) terms
unplacedIn at (TyQual t terms l) =
  flatMap (unplacedTerm (orElseLoc l at)) terms ++ unplacedIn at t
unplacedIn at (TyNamed _ t _) = unplacedIn at t
unplacedIn at (TyConstrained cs t) =
  flatMap
      (c => match c
        Constraint { constraintArgs = args } => flatMap (unplacedIn at) args)
      cs
    ++ unplacedIn at t

unplacedAtom : Option Loc -> EffAtomTy -> List (String, Option Loc)
unplacedAtom at atom = unplacedTerm at atom.eatParam

unplacedTerm : Option Loc -> EffParamTy -> List (String, Option Loc)
unplacedTerm at (EPName n) = unplacedName at n
unplacedTerm at (EPProduct axes) = flatMap (snd >> unplacedTerm at) axes
unplacedTerm _ (EPTop | EPLit _ | EPSet _ | EPIn _ _ _) = []

unplacedName : Option Loc -> String -> List (String, Option Loc)
unplacedName at n = if isSome (unplacedParamProblem n) then [(n, at)] else []
# DESUGAR
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "nameNotAuthorityMsg" false) (mem "unplacedParam" false) (mem "unplacedParamProblem" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" true) (mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "tabNameLookup" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "Loc" false) (mem "TabKey" false) (mem "Ty" true) (mem "TyConOrigin" false) (mem "firstTyLoc" false) (mem "mapTyFull" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true))))
(DTypeSig true "expandAliasHeadTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTy" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig true "aliasParamLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))))
(DFunDef false "aliasParamLabels" ((PVar "mctx") (PVar "key") (PVar "params")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "flatMap") (EVar "authorityKindLabel")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "kinds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "authorityKindLabel" (TyFun (TyTuple (TyCon "String") (TyCon "Kind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))
(DFunDef false "authorityKindLabel" ((PTuple (PVar "p") (PCon "KAuth" (PVar "l") (PCon "False")))) (EListLit (ETuple (EVar "p") (EVar "l"))))
(DFunDef false "authorityKindLabel" (PWild) (EListLit))
(DTypeSig true "expandAliasHeadTyWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTyWith" () (EApp (EVar "expandAliasHeadTyAt") (ELam (PWild PWild) (EListLit))))
(DTypeSig false "expandAliasHeadTyAt" (TyFun (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))))) (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "expandAliasHeadTyAt" ((PVar "labelsOf") (PVar "aliases") (PVar "ty")) (ELetGroup ((lgb "go" (clause ((PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EApp (EVar "go") (EVar "rhs"))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "substAliasArgs") (EApp (EApp (EVar "labelsOf") (EVar "key")) (EVar "params"))) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "rhs")))) (arm PWild () (EVar "t")))))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "ty"))))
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
(DTypeSig false "substAliasArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "substAliasArgs" ((PVar "labels") (PVar "sub") (PVar "rhs")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (EApp (EApp (EVar "substRowTailsAt") (EVar "labels")) (EVar "sub"))) (EVar "rhs")))))
(DTypeSig true "substRowTailsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EVar "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "t")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EVar "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "l")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EApp (EVar "qualifierTermsAt") (EVar "labels")) (EVar "sub")) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EVar "sub"))) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig true "aliasExpansion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "EffLabel") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))))
(DFunDef false "aliasExpansion" ((PVar "alias") (PVar "auths") (PVar "sub") (PVar "rhs")) (EBlock (DoLet false false (PVar "apart") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EVar "unplacedParam") (EVar "alias")) (EVar "p")))))) (EVar "auths"))) (DoLet false true (PVar "renamed") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "p")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "apart"))))) (DoLet false false (PVar "placeable") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "p") (PTuple (PVar "l") (PVar "pat")))) (EIf (EVar "pat") (EListLit) (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "l")))))) (EVar "auths"))) (DoLet false false (PVar "given") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "p") (PVar "arg"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "auths")) (arm (PCon "Some" (PTuple PWild (PCon "True"))) () (EListLit)) (arm PWild () (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "arg"))))))) (EVar "sub"))) (DoExpr (EApp (EApp (EApp (EVar "substAliasArgs") (EVar "placeable")) (EVar "given")) (EApp (EApp (EVar "renameAuthorityNames") (EVar "apart")) (EVar "rhs"))))))
(DTypeSig true "atomUnplaced" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "atomUnplaced" ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "unplacedTerm") (EVar "None")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "renameAuthorityNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "renameAuthorityNames" ((PVar "names") (PVar "ty")) (ELetGroup ((lgb "renamedAt" (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EVar "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "t"))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EVar "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "l"))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EVar "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EApp (EApp (EVar "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyVar" (PVar "n"))) (EApp (EVar "TyVar") (EApp (EVar "name") (EVar "n")))) (clause ((PVar "t")) (EVar "t"))) (lgb "atom" (clause ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "eatParam" (EApp (EVar "term") (EFieldAccess (EVar "a") "eatParam"))))))) (lgb "term" (clause ((PCon "EPName" (PVar "n"))) (EApp (EVar "EPName") (EApp (EVar "name") (EVar "n")))) (clause ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "axis") (PVar "t"))) (ETuple (EVar "axis") (EApp (EVar "term") (EVar "t"))))) (EVar "axes")))) (clause ((PAs "t" (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild)))) (EVar "t"))) (lgb "name" (clause ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "names")))))) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EVar "renamedAt") (EVar "t")) (EVar "False")))) (EVar "ty")))))
(DTypeSig false "atomsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))))
(DFunDef false "atomsAt" ((PVar "labels") (PVar "sub") (PVar "atom")) (EApp (EApp (EVar "map") (ELam ((PVar "term")) (ERecordUpdate (EVar "atom") ((fa "eatParam" (EVar "term")))))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EVar "sub")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "authorityTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "authorityTermsAt" ((PVar "labels") (PVar "sub") (PCon "EPName" (PVar "n"))) (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyAuth" (PVar "terms") PWild))) () (EVar "terms")) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyVar" (PVar "v")))) () (EListLit (EApp (EVar "EPName") (EVar "v")))) (arm PWild () (EListLit (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "authorityTermsAt" (PWild PWild (PVar "term")) (EListLit (EVar "term")))
(DTypeSig false "qualifierTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "qualifierTermsAt" ((PVar "labels") (PVar "sub") (PVar "terms")) (EBlock (DoLet false false (PVar "placed") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "labelledTermsAt") (EVar "labels")) (EVar "sub"))) (EVar "terms"))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "parameterLabel") (EVar "labels"))) (EVar "terms")) (arm (PCons (PCon "EffLabel" (PVar "l") (PVar "o")) PWild) ((GBool (EApp (EApp (EVar "allList") (EVar "isLiteralTerm")) (EVar "placed")))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EVar "placed"))) (arm PWild () (EVar "terms"))))))
(DTypeSig false "labelledTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "labelledTermsAt" ((PVar "labels") (PVar "sub") (PVar "term")) (EMatch (EApp (EApp (EVar "parameterLabel") (EVar "labels")) (EVar "term")) (arm (PCon "Some" (PCon "EffLabel" (PVar "l") (PVar "o"))) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EVar "sub")) (EVar "term")))) (arm (PCon "None") () (EListLit (EVar "term")))))
(DTypeSig false "parameterLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "Option") (TyCon "EffLabel")))))
(DFunDef false "parameterLabel" ((PVar "labels") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")))
(DFunDef false "parameterLabel" (PWild PWild) (EVar "None"))
(DTypeSig false "labelledAt" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))))
(DFunDef false "labelledAt" ((PVar "l") (PVar "o") (PCon "EPLit" (PVar "s"))) (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EVar "o")) (EVar "s")))
(DFunDef false "labelledAt" (PWild PWild (PVar "term")) (EVar "term"))
(DTypeSig false "isLiteralTerm" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isLiteralTerm" ((POr (PCon "EPLit" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "True"))
(DFunDef false "isLiteralTerm" (PWild) (EVar "False"))
(DTypeSig false "spliceRowTails" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceRowTails" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spliceRowTails" ((PVar "sub") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "names")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub")) (arm (PCon "Some" (PCon "TyRow" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyEffect" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyVar" (PVar "v"))) () (ETuple (EVar "atoms") (EBinOp "::" (EVar "v") (EVar "names")))) (arm PWild () (ETuple (EVar "atoms") (EBinOp "::" (EVar "n") (EVar "names"))))))))
(DTypeSig true "refuseUnplacedParams" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "refuseUnplacedParams" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EVar "firstTyLoc") (EVar "ty")))) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))) (EApp (EApp (EVar "unplacedIn") (EVar "None")) (EVar "ty"))))
(DTypeSig false "unplacedIn" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedIn" (PWild (PRec "TyCon" () false)) (EListLit))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "a"))) (EVar "at"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "b"))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "b"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "ts")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "at")))) (EVar "atoms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyRow" (PVar "atoms") PWild (PVar "l"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "atoms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false) () (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "args")))))) (EVar "cs")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DTypeSig false "unplacedAtom" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedAtom" ((PVar "at") (PVar "atom")) (EApp (EApp (EVar "unplacedTerm") (EVar "at")) (EFieldAccess (EVar "atom") "eatParam")))
(DTypeSig false "unplacedTerm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EVar "unplacedTerm") (EVar "at")))) (EVar "axes")))
(DFunDef false "unplacedTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig false "unplacedName" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedName" ((PVar "at") (PVar "n")) (EIf (EApp (EVar "isSome") (EApp (EVar "unplacedParamProblem") (EVar "n"))) (EListLit (ETuple (EVar "n") (EVar "at"))) (EListLit)))
# MARK
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "nameNotAuthorityMsg" false) (mem "unplacedParam" false) (mem "unplacedParamProblem" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" true) (mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "tabNameLookup" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "Loc" false) (mem "TabKey" false) (mem "Ty" true) (mem "TyConOrigin" false) (mem "firstTyLoc" false) (mem "mapTyFull" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true))))
(DTypeSig true "expandAliasHeadTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTy" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig true "aliasParamLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))))
(DFunDef false "aliasParamLabels" ((PVar "mctx") (PVar "key") (PVar "params")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EDictApp "flatMap") (EVar "authorityKindLabel")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "kinds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "authorityKindLabel" (TyFun (TyTuple (TyCon "String") (TyCon "Kind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))
(DFunDef false "authorityKindLabel" ((PTuple (PVar "p") (PCon "KAuth" (PVar "l") (PCon "False")))) (EListLit (ETuple (EVar "p") (EVar "l"))))
(DFunDef false "authorityKindLabel" (PWild) (EListLit))
(DTypeSig true "expandAliasHeadTyWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTyWith" () (EApp (EVar "expandAliasHeadTyAt") (ELam (PWild PWild) (EListLit))))
(DTypeSig false "expandAliasHeadTyAt" (TyFun (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))))) (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "expandAliasHeadTyAt" ((PVar "labelsOf") (PVar "aliases") (PVar "ty")) (ELetGroup ((lgb "go" (clause ((PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EApp (EVar "go") (EVar "rhs"))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "substAliasArgs") (EApp (EApp (EVar "labelsOf") (EVar "key")) (EVar "params"))) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "rhs")))) (arm PWild () (EVar "t")))))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "ty"))))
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
(DTypeSig false "substAliasArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "substAliasArgs" ((PVar "labels") (PVar "sub") (PVar "rhs")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (EApp (EApp (EVar "substRowTailsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "rhs")))))
(DTypeSig true "substRowTailsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "t")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "l")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EApp (EVar "qualifierTermsAt") (EVar "labels")) (EMethodRef "sub")) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig true "aliasExpansion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "EffLabel") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))))
(DFunDef false "aliasExpansion" ((PVar "alias") (PVar "auths") (PVar "sub") (PVar "rhs")) (EBlock (DoLet false false (PVar "apart") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EVar "unplacedParam") (EVar "alias")) (EVar "p")))))) (EVar "auths"))) (DoLet false true (PVar "renamed") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "p")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "apart"))))) (DoLet false false (PVar "placeable") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "p") (PTuple (PVar "l") (PVar "pat")))) (EIf (EVar "pat") (EListLit) (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "l")))))) (EVar "auths"))) (DoLet false false (PVar "given") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "p") (PVar "arg"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "auths")) (arm (PCon "Some" (PTuple PWild (PCon "True"))) () (EListLit)) (arm PWild () (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "arg"))))))) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EApp (EVar "substAliasArgs") (EVar "placeable")) (EVar "given")) (EApp (EApp (EVar "renameAuthorityNames") (EVar "apart")) (EVar "rhs"))))))
(DTypeSig true "atomUnplaced" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "atomUnplaced" ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "unplacedTerm") (EVar "None")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "renameAuthorityNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "renameAuthorityNames" ((PVar "names") (PVar "ty")) (ELetGroup ((lgb "renamedAt" (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EMethodRef "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "t"))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EMethodRef "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "l"))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EMethodRef "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EApp (EApp (EMethodRef "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyVar" (PVar "n"))) (EApp (EVar "TyVar") (EApp (EVar "name") (EVar "n")))) (clause ((PVar "t")) (EVar "t"))) (lgb "atom" (clause ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "eatParam" (EApp (EVar "term") (EFieldAccess (EVar "a") "eatParam"))))))) (lgb "term" (clause ((PCon "EPName" (PVar "n"))) (EApp (EVar "EPName") (EApp (EVar "name") (EVar "n")))) (clause ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "axis") (PVar "t"))) (ETuple (EVar "axis") (EApp (EVar "term") (EVar "t"))))) (EVar "axes")))) (clause ((PAs "t" (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild)))) (EVar "t"))) (lgb "name" (clause ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "names")))))) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EVar "renamedAt") (EVar "t")) (EVar "False")))) (EVar "ty")))))
(DTypeSig false "atomsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))))
(DFunDef false "atomsAt" ((PVar "labels") (PVar "sub") (PVar "atom")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "term")) (ERecordUpdate (EVar "atom") ((fa "eatParam" (EVar "term")))))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EMethodRef "sub")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "authorityTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "authorityTermsAt" ((PVar "labels") (PVar "sub") (PCon "EPName" (PVar "n"))) (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyAuth" (PVar "terms") PWild))) () (EVar "terms")) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyVar" (PVar "v")))) () (EListLit (EApp (EVar "EPName") (EVar "v")))) (arm PWild () (EListLit (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "authorityTermsAt" (PWild PWild (PVar "term")) (EListLit (EVar "term")))
(DTypeSig false "qualifierTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "qualifierTermsAt" ((PVar "labels") (PVar "sub") (PVar "terms")) (EBlock (DoLet false false (PVar "placed") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "labelledTermsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "terms"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "parameterLabel") (EVar "labels"))) (EVar "terms")) (arm (PCons (PCon "EffLabel" (PVar "l") (PVar "o")) PWild) ((GBool (EApp (EApp (EVar "allList") (EVar "isLiteralTerm")) (EVar "placed")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EVar "placed"))) (arm PWild () (EVar "terms"))))))
(DTypeSig false "labelledTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "labelledTermsAt" ((PVar "labels") (PVar "sub") (PVar "term")) (EMatch (EApp (EApp (EVar "parameterLabel") (EVar "labels")) (EVar "term")) (arm (PCon "Some" (PCon "EffLabel" (PVar "l") (PVar "o"))) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EMethodRef "sub")) (EVar "term")))) (arm (PCon "None") () (EListLit (EVar "term")))))
(DTypeSig false "parameterLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "Option") (TyCon "EffLabel")))))
(DFunDef false "parameterLabel" ((PVar "labels") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")))
(DFunDef false "parameterLabel" (PWild PWild) (EVar "None"))
(DTypeSig false "labelledAt" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))))
(DFunDef false "labelledAt" ((PVar "l") (PVar "o") (PCon "EPLit" (PVar "s"))) (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EVar "o")) (EVar "s")))
(DFunDef false "labelledAt" (PWild PWild (PVar "term")) (EVar "term"))
(DTypeSig false "isLiteralTerm" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isLiteralTerm" ((POr (PCon "EPLit" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "True"))
(DFunDef false "isLiteralTerm" (PWild) (EVar "False"))
(DTypeSig false "spliceRowTails" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceRowTails" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spliceRowTails" ((PVar "sub") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "names")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub")) (arm (PCon "Some" (PCon "TyRow" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyEffect" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyVar" (PVar "v"))) () (ETuple (EVar "atoms") (EBinOp "::" (EVar "v") (EVar "names")))) (arm PWild () (ETuple (EVar "atoms") (EBinOp "::" (EVar "n") (EVar "names"))))))))
(DTypeSig true "refuseUnplacedParams" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "refuseUnplacedParams" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EVar "firstTyLoc") (EVar "ty")))) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))) (EApp (EApp (EVar "unplacedIn") (EVar "None")) (EVar "ty"))))
(DTypeSig false "unplacedIn" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedIn" (PWild (PRec "TyCon" () false)) (EListLit))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "a"))) (EVar "at"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "b"))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "b"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "ts")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "at")))) (EVar "atoms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyRow" (PVar "atoms") PWild (PVar "l"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "atoms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "args")))))) (EVar "cs")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DTypeSig false "unplacedAtom" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedAtom" ((PVar "at") (PVar "atom")) (EApp (EApp (EVar "unplacedTerm") (EVar "at")) (EFieldAccess (EVar "atom") "eatParam")))
(DTypeSig false "unplacedTerm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EVar "unplacedTerm") (EVar "at")))) (EVar "axes")))
(DFunDef false "unplacedTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig false "unplacedName" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedName" ((PVar "at") (PVar "n")) (EIf (EApp (EVar "isSome") (EApp (EVar "unplacedParamProblem") (EVar "n"))) (EListLit (ETuple (EVar "n") (EVar "at"))) (EListLit)))
