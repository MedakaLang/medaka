# META
source_lines=243
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_types.mdk - the names in a written type: its heads,
-- constraints, effect labels, authority parameters and kinds.

import support.foreign_names.{interfaceAliases}
import frontend.ast.{
  Loc(..), orElseLoc, Ty(..), EffAtomTy(..), KindAnn(..), firstTyLoc,
  Constraint(..), authTermNames, qualTermLabels, effParamNames
}
import support.name_index.{nsHas}
import support.ordmap.{omHasKey}
import support.util.{contains, lookupAssoc, dedup}
import frontend.resolve_builtins.{isTupleCtorTyName}
import frontend.resolve_env.{Env(..), hasType}
import frontend.resolve_error.{ResError(..), ContextPlace(..)}
import frontend.resolve_refs.{
  checkEffect, ambiguousTypeErrors, ambiguousIfaceErrors
}
import frontend.resolve_suggest.{suggestType}

-- `cur` (Stage B) is the enclosing `ELoc` span threaded from the expr walk (or
-- `None` at decl level).
export
checkType : Option Loc -> Env -> Ty -> List ResError
checkType cur env t = checkTypeIn [] cur env t

-- [t] somewhere a context is not read: [place] says where.  A declaration
-- reads the contexts at the start of a written type, through the effect rows
-- and contexts before it (`sigConstraintsOf`, types/tc_decls_types.mdk); the
-- elaborator drops one anywhere else, so one written there is refused.
export
checkTypeLost : ContextPlace ->
  List String ->
  Option Loc ->
  Env ->
  Ty ->
  List ResError
checkTypeLost place bound cur env t =
  fst (checkTypeGo (Some place) bound cur env t)

-- [bound] is the authority binders in scope: every `(p : T)` arrow domain and
-- every bare name (`Handle p`) written to the LEFT in this signature, plus the
-- enclosing declaration's `Authority`-kinded parameters and a constructor's
-- existential binders.  A row atom's named parameter and a `@p` qualifier
-- must name one of them.  Whether a bare name to the left is an authority or
-- a type variable is the elaborator's question (`Handle`'s declared kind);
-- this pass only knows what was written where.
export
checkTypeIn : List String -> Option Loc -> Env -> Ty -> List ResError
checkTypeIn bound cur env t = fst (checkTypeGo None bound cur env t)

-- One left-to-right pass: every bare name and every named argument the walk
-- passes joins the scope the names to its right may refer to, so the whole
-- signature is walked once (a re-walk of the left operand at every node was
-- quadratic in the type's size).
-- The first argument is where a context at this node would be lost, and `None`
-- while the walk is still at the start of the written type.
checkTypeGo : Option ContextPlace ->
  List String ->
  Option Loc ->
  Env ->
  Ty ->
  (List ResError, List String)
checkTypeGo at0 bound0 cur env x0 = go at0 bound0 x0
  where
    go _ bound (TyCon { tyConName = n, tyConLoc = loc }) =
      let errs =
        if hasType env n || isTupleCtorTyName n then
          -- in scope — but a cross-module duplicate TYPE name (≥2 explicitly-importing
          -- modules) is AMBIGUOUS at this use site (#1110); a type declared in THIS
          -- module answers over every import in the module's scope, so this only fires
          -- on a genuine import collision.  Exactly the ctor peer's guard in `checkPat`'s PCon arm.
          ambiguousTypeErrors env n (orElseLoc loc cur)
        else
          unknownTypeErrors env n (orElseLoc loc cur)
      (errs, bound)
    -- (helper below `checkType`) — accept the bare tuple type constructors
    -- `(,)`…`(,,,,)` (which the parser lowers to `TyCon "__tupleN__"`, arities 2–5)
    -- as known type names WITHOUT adding them to `env.types`/`primitiveTypes`: those
    -- feed the emitter's per-head default-method enumeration, and a spurious
    -- `__tupleN__` head there makes it try to emit a `Bimappable` default at a tuple
    -- with no `bimap` impl.  Kept in sync with the parser's `tupleCtorTyName` and
    -- typecheck's `tupleHeadTagTc`.
    go _ bound (TyVar n) = ([], n :: bound)
    go _ bound (TyApp a b) =
      let (e1, b1) = go inside bound a
      let (e2, b2) = go inside b1 b
      (e1 ++ e2, b2)
    -- A written domain names a label as a row atom does, and is checked as one.
    go _ bound (TyFun (TyNamed n a d) b) =
      let (e1, b1) = go inside bound a
      let ed = match d
        Some atom => checkEffAtoms b1 cur env [atom]
        None => []
      let (e2, b2) = go inside (n :: b1) b
      (e1 ++ ed ++ e2, b2)
    go _ bound (TyFun a b) =
      let (e1, b1) = go inside bound a
      let (e2, b2) = go inside b1 b
      (e1 ++ e2, b2)
    go _ bound (TyTuple ts) = checkTypesGo bound cur env ts
    go at bound (TyEffect labels _ t) =
      let errs = checkEffAtoms bound cur env labels
      let (e2, b2) = go at bound t
      (errs ++ e2, b2)
    go _ bound (TyNamed n t _) =
      ([MisplacedAuthorityBinder n (orElseLoc (firstTyLoc t) cur)], bound)
    go _ bound (TyQual t ps l) =
      let (e1, b1) = go inside bound t
      (
        e1
          ++ flatMap
            (checkAuthorityName b1 (orElseLoc l cur))
            (authTermNames ps)
          ++ flatMap (checkEffect (orElseLoc l cur) env) (qualTermLabels ps),
        b1,
      )
    go at bound (TyConstrained cs t) =
      let lost = match at
        None => []
        Some place => [
          MisplacedContext
            place
            (map (c => c.constraintHead) cs)
            (orElseLoc (firstConstraintLoc cs) cur),
        ]
      let errs = flatMap (checkConstraint cur env) cs
      -- What a context names, the type under it may name (EFFECTS-SEMANTICS §6.9).
      let (_, stated) =
        checkTypesGo bound cur env (flatMap (c => c.constraintArgs) cs)
      let (e2, b2) = go at stated t
      (lost ++ errs ++ e2, b2)
    -- A bare row atom (#997) wraps no inner type, but its labels are the same
    -- written effect labels a `TyEffect` carries — validate them the same way.
    go _ bound (TyRow labels _ _) = (checkEffAtoms bound cur env labels, bound)
    -- A written authority term binds the names it joins, as a bare index name
    -- (`Handle p`) does; its literals name nothing.
    go _ bound (TyAuth ps _) = ([], authTermNames ps ++ bound)
    -- below the start of the written type
    inside = Some InsideType

firstConstraintLoc : List Constraint -> Option Loc
firstConstraintLoc [] = None
firstConstraintLoc (c :: rest) =
  orElseLoc c.constraintLoc (firstConstraintLoc rest)

-- Tuple components bind left to right, as arrow domains do.
checkTypesGo : List String ->
  Option Loc ->
  Env ->
  List Ty ->
  (List ResError, List String)
checkTypesGo bound0 cur env xs0 = go bound0 xs0
  where
    go bound [] = ([], bound)
    go bound (t :: ts) =
      let (e1, b1) = checkTypeGo (Some InsideType) bound cur env t
      let (e2, b2) = go b1 ts
      (e1 ++ e2, b2)

-- The names a declaration head binds as authorities: its `Authority`-kinded
-- parameters (positional with the name list, as the kinds are stored).
export
authorityParams : List String -> List (Option KindAnn) -> List String
authorityParams (p :: ps) ((Some (KindAuthority _ _ _ _)) :: ks) =
  p :: authorityParams ps ks
authorityParams (_ :: ps) (_ :: ks) = authorityParams ps ks
authorityParams _ _ = []

-- The effect labels a head's kinds and a constructor's binders name, each
-- checked like a label written in a row: unknown or ambiguous is an error.
export
checkKindLabels : Env -> List (Option KindAnn) -> List ResError
checkKindLabels env kinds = flatMap (checkKindLabel env) kinds

checkKindLabel : Env -> Option KindAnn -> List ResError
checkKindLabel env (Some (KindAuthority l _ _ loc)) = checkEffect loc env l
checkKindLabel _ _ = []

export
checkBinderLabels : Env -> List (String, KindAnn) -> List ResError
checkBinderLabels env binders =
  flatMap (b => checkKindLabel env (Some (snd b))) binders

checkEffAtoms : List String ->
  Option Loc ->
  Env ->
  List EffAtomTy ->
  List ResError
-- An atom's own span locates its diagnostics; the enclosing expression's is
-- the fallback for an atom a tool synthesised without one.
checkEffAtoms bound cur env atoms =
  flatMap
    (a =>
      checkEffect (orElseLoc a.eatLoc cur) env a.eatLabel
        ++ flatMap
          (checkAuthorityName bound (orElseLoc a.eatLoc cur))
          (effParamNames a.eatParam))
    atoms

checkAuthorityName : List String -> Option Loc -> String -> List ResError
checkAuthorityName bound cur n =
  if contains n bound then [] else [UnboundAuthority n cur]

checkConstraint : Option Loc -> Env -> Constraint -> List ResError
checkConstraint cur env (Constraint { constraintHead = iface, constraintArgs = args, constraintLoc = loc }) =
  (if omHasKey iface env.interfaces then
      ambiguousIfaceErrors env iface loc
    else if hasType env iface then
      [TypeAsInterface iface loc]
    else
      [UnknownInterface iface loc])
    ++ flatMap (checkTypeLost InsideType [] cur env) args

-- "did you mean" for an unknown TYPE name: an exact curated Haskell-alias
-- match takes priority; otherwise same policy as `suggestName` (nearest by
-- edit distance, ≤ min(2, len/3), names shorter than 3 chars never suggest),
-- candidates drawn from the in-scope type names (builtins + user
-- `data`/`type`/`record` + imported) rather than value names.
-- The error for [n], a type name nothing in scope answers: the import that
-- would bind it when a module the file imports exports it, and otherwise the
-- nearest type name in scope.
unknownTypeErrors : Env -> String -> Option Loc -> List ResError
unknownTypeErrors env n loc = match dedup (modulesExportingType env n)
  [] => match interfaceMeant env n
    Some iface => [InterfaceAsType n iface loc]
    None => [UnknownType n loc (suggestType env n)]
  mods => [UnknownTypeExported n mods loc]

-- The interface in scope that [n], which names no type, is or is another language's
-- name for.
interfaceMeant : Env -> String -> Option String
interfaceMeant env n =
  let named = optionOr n (lookupAssoc n interfaceAliases)
  if omHasKey named env.interfaces then Some named else None

-- module ids, of the modules this file imports, that export a type [n]
modulesExportingType : Env -> String -> List String
modulesExportingType env n =
  filter
    (mid => match env.exportsOf mid
      Some exp => nsHas n exp.typeSet
      None => False)
    (map fst env.importedModuleValues)
# DESUGAR
(DUse false (UseGroup ("support" "foreign_names") ((mem "interfaceAliases" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "orElseLoc" false) (mem "Ty" true) (mem "EffAtomTy" true) (mem "KindAnn" true) (mem "firstTyLoc" false) (mem "Constraint" true) (mem "authTermNames" false) (mem "qualTermLabels" false) (mem "effParamNames" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "lookupAssoc" false) (mem "dedup" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "isTupleCtorTyName" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "hasType" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "ContextPlace" true))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "checkEffect" false) (mem "ambiguousTypeErrors" false) (mem "ambiguousIfaceErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "suggestType" false))))
(DTypeSig true "checkType" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkType" ((PVar "cur") (PVar "env") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "checkTypeIn") (EListLit)) (EVar "cur")) (EVar "env")) (EVar "t")))
(DTypeSig true "checkTypeLost" (TyFun (TyCon "ContextPlace") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkTypeLost" ((PVar "place") (PVar "bound") (PVar "cur") (PVar "env") (PVar "t")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeGo") (EApp (EVar "Some") (EVar "place"))) (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "t"))))
(DTypeSig true "checkTypeIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkTypeIn" ((PVar "bound") (PVar "cur") (PVar "env") (PVar "t")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeGo") (EVar "None")) (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "t"))))
(DTypeSig false "checkTypeGo" (TyFun (TyApp (TyCon "Option") (TyCon "ContextPlace")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "checkTypeGo" ((PVar "at0") (PVar "bound0") (PVar "cur") (PVar "env") (PVar "x0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "bound") (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc"))) false)) (EBlock (DoLet false false (PVar "errs") (EIf (EBinOp "||" (EApp (EApp (EVar "hasType") (EVar "env")) (EVar "n")) (EApp (EVar "isTupleCtorTyName") (EVar "n"))) (EApp (EApp (EApp (EVar "ambiguousTypeErrors") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "cur"))) (EApp (EApp (EApp (EVar "unknownTypeErrors") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "cur"))))) (DoExpr (ETuple (EVar "errs") (EVar "bound"))))) (clause (PWild (PVar "bound") (PCon "TyVar" (PVar "n"))) (ETuple (EListLit) (EBinOp "::" (EVar "n") (EVar "bound")))) (clause (PWild (PVar "bound") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "a"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "b1")) (EVar "b"))) (DoExpr (ETuple (EBinOp "++" (EVar "e1") (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") (PVar "d")) (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "a"))) (DoLet false false (PVar "ed") (EMatch (EVar "d") (arm (PCon "Some" (PVar "atom")) () (EApp (EApp (EApp (EApp (EVar "checkEffAtoms") (EVar "b1")) (EVar "cur")) (EVar "env")) (EListLit (EVar "atom")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EBinOp "::" (EVar "n") (EVar "b1"))) (EVar "b"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "e1") (EVar "ed")) (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "a"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "b1")) (EVar "b"))) (DoExpr (ETuple (EBinOp "++" (EVar "e1") (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EApp (EVar "checkTypesGo") (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "ts"))) (clause ((PVar "at") (PVar "bound") (PCon "TyEffect" (PVar "labels") PWild (PVar "t"))) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EApp (EApp (EVar "checkEffAtoms") (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "labels"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "bound")) (EVar "t"))) (DoExpr (ETuple (EBinOp "++" (EVar "errs") (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyNamed" (PVar "n") (PVar "t") PWild)) (ETuple (EListLit (EApp (EApp (EVar "MisplacedAuthorityBinder") (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "cur")))) (EVar "bound"))) (clause (PWild (PVar "bound") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "t"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "e1") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkAuthorityName") (EVar "b1")) (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "cur")))) (EApp (EVar "authTermNames") (EVar "ps")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkEffect") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "cur"))) (EVar "env"))) (EApp (EVar "qualTermLabels") (EVar "ps")))) (EVar "b1"))))) (clause ((PVar "at") (PVar "bound") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "lost") (EMatch (EVar "at") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "place")) () (EListLit (EApp (EApp (EApp (EVar "MisplacedContext") (EVar "place")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstConstraintLoc") (EVar "cs"))) (EVar "cur"))))))) (DoLet false false (PVar "errs") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkConstraint") (EVar "cur")) (EVar "env"))) (EVar "cs"))) (DoLet false false (PTuple PWild (PVar "stated")) (EApp (EApp (EApp (EApp (EVar "checkTypesGo") (EVar "bound")) (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EVar "cs")))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "stated")) (EVar "t"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "lost") (EVar "errs")) (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyRow" (PVar "labels") PWild PWild)) (ETuple (EApp (EApp (EApp (EApp (EVar "checkEffAtoms") (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "labels")) (EVar "bound"))) (clause (PWild (PVar "bound") (PCon "TyAuth" (PVar "ps") PWild)) (ETuple (EListLit) (EBinOp "++" (EApp (EVar "authTermNames") (EVar "ps")) (EVar "bound"))))) (lgb "inside" (clause () (EApp (EVar "Some") (EVar "InsideType"))))) (EApp (EApp (EApp (EVar "go") (EVar "at0")) (EVar "bound0")) (EVar "x0"))))
(DTypeSig false "firstConstraintLoc" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstConstraintLoc" ((PList)) (EVar "None"))
(DFunDef false "firstConstraintLoc" ((PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "c") "constraintLoc")) (EApp (EVar "firstConstraintLoc") (EVar "rest"))))
(DTypeSig false "checkTypesGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "checkTypesGo" ((PVar "bound0") (PVar "cur") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList)) (ETuple (EListLit) (EVar "bound"))) (clause ((PVar "bound") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeGo") (EApp (EVar "Some") (EVar "InsideType"))) (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "t"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EVar "go") (EVar "b1")) (EVar "ts"))) (DoExpr (ETuple (EBinOp "++" (EVar "e1") (EVar "e2")) (EVar "b2"))))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0"))))
(DTypeSig true "authorityParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "authorityParams" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) (PVar "ks"))) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))))
(DFunDef false "authorityParams" ((PCons PWild (PVar "ps")) (PCons PWild (PVar "ks"))) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks")))
(DFunDef false "authorityParams" (PWild PWild) (EListLit))
(DTypeSig true "checkKindLabels" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkKindLabels" ((PVar "env") (PVar "kinds")) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkKindLabel") (EVar "env"))) (EVar "kinds")))
(DTypeSig false "checkKindLabel" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkKindLabel" ((PVar "env") (PCon "Some" (PCon "KindAuthority" (PVar "l") PWild PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "checkEffect") (EVar "loc")) (EVar "env")) (EVar "l")))
(DFunDef false "checkKindLabel" (PWild PWild) (EListLit))
(DTypeSig true "checkBinderLabels" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkBinderLabels" ((PVar "env") (PVar "binders")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "checkKindLabel") (EVar "env")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b")))))) (EVar "binders")))
(DTypeSig false "checkEffAtoms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkEffAtoms" ((PVar "bound") (PVar "cur") (PVar "env") (PVar "atoms")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EBinOp "++" (EApp (EApp (EApp (EVar "checkEffect") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "a") "eatLoc")) (EVar "cur"))) (EVar "env")) (EFieldAccess (EVar "a") "eatLabel")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkAuthorityName") (EVar "bound")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "a") "eatLoc")) (EVar "cur")))) (EApp (EVar "effParamNames") (EFieldAccess (EVar "a") "eatParam")))))) (EVar "atoms")))
(DTypeSig false "checkAuthorityName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkAuthorityName" ((PVar "bound") (PVar "cur") (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "bound")) (EListLit) (EListLit (EApp (EApp (EVar "UnboundAuthority") (EVar "n")) (EVar "cur")))))
(DTypeSig false "checkConstraint" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkConstraint" ((PVar "cur") (PVar "env") (PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args")) (rf "constraintLoc" (PVar "loc"))) false)) (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc")) (EIf (EApp (EApp (EVar "hasType") (EVar "env")) (EVar "iface")) (EListLit (EApp (EApp (EVar "TypeAsInterface") (EVar "iface")) (EVar "loc"))) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc"))))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "InsideType")) (EListLit)) (EVar "cur")) (EVar "env"))) (EVar "args"))))
(DTypeSig false "unknownTypeErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "unknownTypeErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "modulesExportingType") (EVar "env")) (EVar "n"))) (arm (PList) () (EMatch (EApp (EApp (EVar "interfaceMeant") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "iface")) () (EListLit (EApp (EApp (EApp (EVar "InterfaceAsType") (EVar "n")) (EVar "iface")) (EVar "loc")))) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "suggestType") (EVar "env")) (EVar "n"))))))) (arm (PVar "mods") () (EListLit (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EVar "mods")) (EVar "loc"))))))
(DTypeSig false "interfaceMeant" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "interfaceMeant" ((PVar "env") (PVar "n")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "interfaceAliases")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "named")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EVar "Some") (EVar "named")) (EVar "None")))))
(DTypeSig false "modulesExportingType" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesExportingType" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "mid")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "typeSet"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "env") "importedModuleValues"))))
# MARK
(DUse false (UseGroup ("support" "foreign_names") ((mem "interfaceAliases" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "orElseLoc" false) (mem "Ty" true) (mem "EffAtomTy" true) (mem "KindAnn" true) (mem "firstTyLoc" false) (mem "Constraint" true) (mem "authTermNames" false) (mem "qualTermLabels" false) (mem "effParamNames" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "lookupAssoc" false) (mem "dedup" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "isTupleCtorTyName" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "hasType" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "ContextPlace" true))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "checkEffect" false) (mem "ambiguousTypeErrors" false) (mem "ambiguousIfaceErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "suggestType" false))))
(DTypeSig true "checkType" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkType" ((PVar "cur") (PVar "env") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "checkTypeIn") (EListLit)) (EVar "cur")) (EVar "env")) (EVar "t")))
(DTypeSig true "checkTypeLost" (TyFun (TyCon "ContextPlace") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkTypeLost" ((PVar "place") (PVar "bound") (PVar "cur") (PVar "env") (PVar "t")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeGo") (EApp (EVar "Some") (EVar "place"))) (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "t"))))
(DTypeSig true "checkTypeIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkTypeIn" ((PVar "bound") (PVar "cur") (PVar "env") (PVar "t")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeGo") (EVar "None")) (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "t"))))
(DTypeSig false "checkTypeGo" (TyFun (TyApp (TyCon "Option") (TyCon "ContextPlace")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Ty") (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "checkTypeGo" ((PVar "at0") (PVar "bound0") (PVar "cur") (PVar "env") (PVar "x0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "bound") (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc"))) false)) (EBlock (DoLet false false (PVar "errs") (EIf (EBinOp "||" (EApp (EApp (EVar "hasType") (EVar "env")) (EVar "n")) (EApp (EVar "isTupleCtorTyName") (EVar "n"))) (EApp (EApp (EApp (EVar "ambiguousTypeErrors") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "cur"))) (EApp (EApp (EApp (EVar "unknownTypeErrors") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "cur"))))) (DoExpr (ETuple (EVar "errs") (EVar "bound"))))) (clause (PWild (PVar "bound") (PCon "TyVar" (PVar "n"))) (ETuple (EListLit) (EBinOp "::" (EVar "n") (EVar "bound")))) (clause (PWild (PVar "bound") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "a"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "b1")) (EVar "b"))) (DoExpr (ETuple (EBinOp "++" (EVar "e1") (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") (PVar "d")) (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "a"))) (DoLet false false (PVar "ed") (EMatch (EVar "d") (arm (PCon "Some" (PVar "atom")) () (EApp (EApp (EApp (EApp (EVar "checkEffAtoms") (EVar "b1")) (EVar "cur")) (EVar "env")) (EListLit (EVar "atom")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EBinOp "::" (EVar "n") (EVar "b1"))) (EVar "b"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "e1") (EVar "ed")) (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "a"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "b1")) (EVar "b"))) (DoExpr (ETuple (EBinOp "++" (EVar "e1") (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EApp (EVar "checkTypesGo") (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "ts"))) (clause ((PVar "at") (PVar "bound") (PCon "TyEffect" (PVar "labels") PWild (PVar "t"))) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EApp (EApp (EVar "checkEffAtoms") (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "labels"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "bound")) (EVar "t"))) (DoExpr (ETuple (EBinOp "++" (EVar "errs") (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyNamed" (PVar "n") (PVar "t") PWild)) (ETuple (EListLit (EApp (EApp (EVar "MisplacedAuthorityBinder") (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "cur")))) (EVar "bound"))) (clause (PWild (PVar "bound") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EVar "go") (EVar "inside")) (EVar "bound")) (EVar "t"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "e1") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkAuthorityName") (EVar "b1")) (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "cur")))) (EApp (EVar "authTermNames") (EVar "ps")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkEffect") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "cur"))) (EVar "env"))) (EApp (EVar "qualTermLabels") (EVar "ps")))) (EVar "b1"))))) (clause ((PVar "at") (PVar "bound") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "lost") (EMatch (EVar "at") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "place")) () (EListLit (EApp (EApp (EApp (EVar "MisplacedContext") (EVar "place")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstConstraintLoc") (EVar "cs"))) (EVar "cur"))))))) (DoLet false false (PVar "errs") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkConstraint") (EVar "cur")) (EVar "env"))) (EVar "cs"))) (DoLet false false (PTuple PWild (PVar "stated")) (EApp (EApp (EApp (EApp (EVar "checkTypesGo") (EVar "bound")) (EVar "cur")) (EVar "env")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EVar "cs")))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "stated")) (EVar "t"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "lost") (EVar "errs")) (EVar "e2")) (EVar "b2"))))) (clause (PWild (PVar "bound") (PCon "TyRow" (PVar "labels") PWild PWild)) (ETuple (EApp (EApp (EApp (EApp (EVar "checkEffAtoms") (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "labels")) (EVar "bound"))) (clause (PWild (PVar "bound") (PCon "TyAuth" (PVar "ps") PWild)) (ETuple (EListLit) (EBinOp "++" (EApp (EVar "authTermNames") (EVar "ps")) (EVar "bound"))))) (lgb "inside" (clause () (EApp (EVar "Some") (EVar "InsideType"))))) (EApp (EApp (EApp (EVar "go") (EVar "at0")) (EVar "bound0")) (EVar "x0"))))
(DTypeSig false "firstConstraintLoc" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstConstraintLoc" ((PList)) (EVar "None"))
(DFunDef false "firstConstraintLoc" ((PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "c") "constraintLoc")) (EApp (EVar "firstConstraintLoc") (EVar "rest"))))
(DTypeSig false "checkTypesGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "checkTypesGo" ((PVar "bound0") (PVar "cur") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList)) (ETuple (EListLit) (EVar "bound"))) (clause ((PVar "bound") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "e1") (PVar "b1")) (EApp (EApp (EApp (EApp (EApp (EVar "checkTypeGo") (EApp (EVar "Some") (EVar "InsideType"))) (EVar "bound")) (EVar "cur")) (EVar "env")) (EVar "t"))) (DoLet false false (PTuple (PVar "e2") (PVar "b2")) (EApp (EApp (EVar "go") (EVar "b1")) (EVar "ts"))) (DoExpr (ETuple (EBinOp "++" (EVar "e1") (EVar "e2")) (EVar "b2"))))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0"))))
(DTypeSig true "authorityParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "authorityParams" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) (PVar "ks"))) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks"))))
(DFunDef false "authorityParams" ((PCons PWild (PVar "ps")) (PCons PWild (PVar "ks"))) (EApp (EApp (EVar "authorityParams") (EVar "ps")) (EVar "ks")))
(DFunDef false "authorityParams" (PWild PWild) (EListLit))
(DTypeSig true "checkKindLabels" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkKindLabels" ((PVar "env") (PVar "kinds")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkKindLabel") (EVar "env"))) (EVar "kinds")))
(DTypeSig false "checkKindLabel" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkKindLabel" ((PVar "env") (PCon "Some" (PCon "KindAuthority" (PVar "l") PWild PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "checkEffect") (EVar "loc")) (EVar "env")) (EVar "l")))
(DFunDef false "checkKindLabel" (PWild PWild) (EListLit))
(DTypeSig true "checkBinderLabels" (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "checkBinderLabels" ((PVar "env") (PVar "binders")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "checkKindLabel") (EVar "env")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b")))))) (EVar "binders")))
(DTypeSig false "checkEffAtoms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkEffAtoms" ((PVar "bound") (PVar "cur") (PVar "env") (PVar "atoms")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EBinOp "++" (EApp (EApp (EApp (EVar "checkEffect") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "a") "eatLoc")) (EVar "cur"))) (EVar "env")) (EFieldAccess (EVar "a") "eatLabel")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkAuthorityName") (EVar "bound")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "a") "eatLoc")) (EVar "cur")))) (EApp (EVar "effParamNames") (EFieldAccess (EVar "a") "eatParam")))))) (EVar "atoms")))
(DTypeSig false "checkAuthorityName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkAuthorityName" ((PVar "bound") (PVar "cur") (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "bound")) (EListLit) (EListLit (EApp (EApp (EVar "UnboundAuthority") (EVar "n")) (EVar "cur")))))
(DTypeSig false "checkConstraint" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkConstraint" ((PVar "cur") (PVar "env") (PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args")) (rf "constraintLoc" (PVar "loc"))) false)) (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EApp (EApp (EVar "ambiguousIfaceErrors") (EVar "env")) (EVar "iface")) (EVar "loc")) (EIf (EApp (EApp (EVar "hasType") (EVar "env")) (EVar "iface")) (EListLit (EApp (EApp (EVar "TypeAsInterface") (EVar "iface")) (EVar "loc"))) (EListLit (EApp (EApp (EVar "UnknownInterface") (EVar "iface")) (EVar "loc"))))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "checkTypeLost") (EVar "InsideType")) (EListLit)) (EVar "cur")) (EVar "env"))) (EVar "args"))))
(DTypeSig false "unknownTypeErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "unknownTypeErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "modulesExportingType") (EVar "env")) (EVar "n"))) (arm (PList) () (EMatch (EApp (EApp (EVar "interfaceMeant") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "iface")) () (EListLit (EApp (EApp (EApp (EVar "InterfaceAsType") (EVar "n")) (EVar "iface")) (EVar "loc")))) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "suggestType") (EVar "env")) (EVar "n"))))))) (arm (PVar "mods") () (EListLit (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EVar "mods")) (EVar "loc"))))))
(DTypeSig false "interfaceMeant" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "interfaceMeant" ((PVar "env") (PVar "n")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "interfaceAliases")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "named")) (EFieldAccess (EVar "env") "interfaces")) (EApp (EVar "Some") (EVar "named")) (EVar "None")))))
(DTypeSig false "modulesExportingType" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesExportingType" ((PVar "env") (PVar "n")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "mid")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "typeSet"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "env") "importedModuleValues"))))
