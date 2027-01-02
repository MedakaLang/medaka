# META
source_lines=269
stages=DESUGAR,MARK
# SOURCE
-- `TcEnv`, the term environment: lookup of a variable, a constructor or a record by name or
-- identity, and extension by a binding, a method row or an abstraction's reading of a `let`.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_diag` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_types.{ModuleCtx(..), TcEnv(..), dynFor}
import types.tc_slots.{MethodSchemeRow(..), CDeclared}
import types.tc_decl_envs.{RecordInfo(..)}
import types.tc_method_env.{methodRowCanCarry}
import types.tc_bindings.{EnvBinding(..), ValueScheme(..)}
import frontend.ast.{
  BinderId, Expr(..), Ident(..), Ns(..), TyConOrigin(..), mkIdent
}
import types.repr.{Mono(..), Scheme(..)}
import types.effect_infer.{AlphaBinder(..)}
import support.ordmap.{
  omEmpty,
  omFromPairs,
  omHasKey,
  omInsert,
  omLookup,
}
import types.registry.{SpellingPop, spInsert, spLookup}

-- Recursive contracts precede body generalization. Their predicate templates
-- belong to the same allocation as their scheme, not the final definition's ids.
export
bindingDeclared : TcEnv -> String -> Option CDeclared
bindingDeclared env name = do
  binding <- lookupBinding env name
  binding.ebValue.vsDeclared

export
lookupBinding : TcEnv -> String -> Option EnvBinding
lookupBinding env n = omLookup n env.teVars

export
lookupVar : TcEnv -> String -> Option Scheme
lookupVar env n = match omLookup n env.teVars
  Some binding => Some binding.ebValue.vsScheme
  None => lookupCtorIdent env None n

export
lookupMethodRow : TcEnv -> String -> Option MethodSchemeRow
lookupMethodRow env n = do
  binding <- lookupBinding env n
  binding.ebMethodRow

-- The scheme of the constructor an occurrence spelled [n] denotes, [origin]
-- being the declaring module resolve stamped on the occurrence.
export
lookupCtor : TcEnv -> TyConOrigin -> String -> Option Scheme
lookupCtor env origin n = lookupCtorIdent env (mkIdent NsCtor origin n) n

-- As `lookupCtor`, for an occurrence that carries the constructor's own identity.
export
lookupCtorIdent : TcEnv -> Option Ident -> String -> Option Scheme
lookupCtorIdent env ident n = spLookup ident n env.teCtors

export
extendVar : TcEnv -> String -> Scheme -> TcEnv
extendVar env n s =
  { env | teVars = omInsert n (ordinaryEnvBinding s) env.teVars }

export
extendVars : TcEnv -> List (String, Scheme) -> TcEnv
extendVars env vars =
  extendBindings env (map ((n, s) => (n, ordinaryEnvBinding s)) vars)

export
extendMethodRow : TcEnv -> String -> MethodSchemeRow -> TcEnv
extendMethodRow env n row =
  { env | teVars = omInsert n (methodEnvBinding row) env.teVars }

export
extendMethodRows : TcEnv -> List MethodSchemeRow -> TcEnv
extendMethodRows env [] = env
extendMethodRows env (row :: rest) =
  let env2 =
    if methodRowCanCarry row then
      extendMethodRow env row.msrName row
    else
      extendVar env row.msrName row.msrScheme
  extendMethodRows env2 rest

export
extendBindings : TcEnv -> List (String, EnvBinding) -> TcEnv
extendBindings env [] = env
extendBindings env bindings = { env |
  teVars = omFromPairs bindings env.teVars,
}

-- A selected standalone is a term binding, even when a method is also visible
-- under its spelling. Keep both descriptors in the lexical environment. A local
-- binder replaces the complete entry, so no hidden outer initializer survives.
export
lookupStandaloneValue : TcEnv -> String -> Option ValueScheme
lookupStandaloneValue env name = do
  binding <- lookupBinding env name
  binding.ebStandalone

-- #739: is [name] an imported or constrained prelude value (has a known source module)?  A miss in
-- the qual constraint table for such a name is authoritative ("unconstrained in its
-- source"), so `declaredConstraintFor` must NOT fall through to the source-blind bare-name
-- table for it.  A local name and an unconstrained prelude one are absent here.
export
hasImportDefiner : ModuleCtx -> String -> Bool
hasImportDefiner mctx name =
  isSome (omLookup name mctx.mcCells.currentImportDefinersRef.value)

export
bindingWithStandalone : EnvBinding -> ValueScheme -> EnvBinding
bindingWithStandalone binding source = EnvBinding {
  ebValue = binding.ebValue,
  ebMethodRow = binding.ebMethodRow,
  ebStandalone = Some source,
  ebBuiltBy = None,
}

export
extendTermBindings : TcEnv -> List (String, Scheme) -> TcEnv
extendTermBindings env bindings =
  fold
    (acc (name, scheme) => extendBindings acc [
      (
        name,
        bindingWithStandalone
          (ordinaryEnvBinding scheme)
          (ordinaryValueScheme scheme),
      ),
    ])
    env
    bindings

-- Every binder of a body (`let`, `where`, lambda, pattern, prop and `do` binders) is
-- entered through these, so `lookupLocalFlag` answers for it.
-- A local binder shadows the α-let entry of its name: the abstraction reads
-- a name by its binding, never by a spelling an outer let happens to share.
export
extendLocalVar : TcEnv -> String -> Scheme -> TcEnv
extendLocalVar env n s = extendLocalAs AParam env n s

extendLocalAs : AlphaBinder -> TcEnv -> String -> Scheme -> TcEnv
extendLocalAs binder env n s = { env |
  teVars = omInsert n (ordinaryEnvBinding s) env.teVars,
  teAlphaLets = (n, binder) :: env.teAlphaLets,
  teIsLocal = omInsert n True env.teIsLocal,
}

-- [env] with the local [n] bound to the value of [rhs].  A `let` of a value
-- does not see itself, so the abstraction reads [rhs] in the scope before it:
-- a name [rhs] shares with [n] is the binding [n] hides.
export
extendLocalLet : TcEnv -> String -> Scheme -> Expr -> TcEnv
extendLocalLet env n s rhs = extendLocalAs (ALet rhs) env n s

export
extendLocalVars : TcEnv -> List (String, Scheme) -> TcEnv
extendLocalVars env vars = fold (acc (n, s) => extendLocalVar acc n s) env vars

-- [n], bound in [env] by the as-pattern binder of [built], holds a value the
-- constructor of [built] built.
export
builtBy : TcEnv -> (String, (BinderId, Ident)) -> TcEnv
builtBy env (n, built) = match omLookup n env.teVars
  Some binding => { env |
    teVars = omInsert n { binding | ebBuiltBy = Some built } env.teVars,
  }
  None => env

-- The constructor that built the value [n] holds and the as-pattern binder
-- that says so, where the binding of [n] in scope is that binder's.
export
lookupBuiltBy : TcEnv -> String -> Option (BinderId, Ident)
lookupBuiltBy env n = do
  binding <- omLookup n env.teVars
  binding.ebBuiltBy

-- Whether [n] is bound in a body: the map holds a name only `extendLocalAs` entered.
export
lookupLocalFlag : TcEnv -> String -> Bool
lookupLocalFlag env n = omHasKey n env.teIsLocal

-- [env] with the constructor [n] of the type [owner] that the module [origin]
-- declares.
export
addCtor : TcEnv -> TyConOrigin -> String -> String -> Scheme -> TcEnv
addCtor env origin owner n s =
  { env | teCtors = spInsert (mkIdent NsCtor origin n) n owner s env.teCtors }

-- An environment holding the constructors [cs] and nothing else, in the module [mctx].
export
withCtors : ModuleCtx -> SpellingPop Scheme -> TcEnv
withCtors mctx cs = TcEnv {
  teVars = omEmpty,
  teCtors = cs,
  teAlphaLets = [],
  teIsLocal = omEmpty,
  teCopiedBase = None,
  teDyn = dynFor mctx,
}

-- [n], already bound in [env], read by the abstraction as [rhs].  The entry
-- sits over the binding's own, so [rhs] does not read an outer definition of
-- the name: this is for a binding whose right-hand side sees itself, a
-- recursive `let` or a member of a group.
export
seedAlphaLets : TcEnv -> String -> Expr -> TcEnv
seedAlphaLets env n rhs =
  { env | teAlphaLets = (n, ALet rhs) :: env.teAlphaLets }

-- read the accumulated α-let scope (for the hole-fill site)
export
envAlphaLets : TcEnv -> List (String, AlphaBinder)
envAlphaLets env = env.teAlphaLets

-- The checked type of a name in scope, for the abstraction's variable rule.  A
-- name whose scheme quantifies has no one type: each use has its own, and the
-- scheme's variables are not a use's to unify.
export
envVarType : TcEnv -> String -> Option Mono
envVarType env x = do
  b <- lookupBinding env x
  match b.ebValue.vsScheme
    Forall [] [] [] _ _ ty => Some ty
    _ => None

-- The record declared latest under the spelling [name], for a reader with no
-- identity to ask by.
export
lookupRecordByName : ModuleCtx -> String -> Option RecordInfo
lookupRecordByName mctx name =
  spLookup None name mctx.mcCells.recordPopRef.value

-- The record a head spelled [name] names, [origin] being the declaring module
-- the stamp gave the constructor the head binds.  A bound constructor that is
-- not a record (a positional `R` beside an imported record type `R`) answers
-- nothing.
export
lookupHeadRecord : ModuleCtx -> String -> TyConOrigin -> Option RecordInfo
lookupHeadRecord mctx name origin =
  spLookup (mkIdent NsCtor origin name) name mctx.mcCells.recordPopRef.value

-- Compatibility projection for the existing term environment and scheme output.
export
legacyMethodSchemes : List MethodSchemeRow -> List (String, Scheme)
legacyMethodSchemes rows = map (row => (row.msrName, row.msrScheme)) rows

export
ordinaryEnvBinding : Scheme -> EnvBinding
ordinaryEnvBinding scheme = EnvBinding {
  ebValue = ordinaryValueScheme scheme,
  ebMethodRow = None,
  ebStandalone = None,
  ebBuiltBy = None,
}

ordinaryValueScheme : Scheme -> ValueScheme
ordinaryValueScheme scheme =
  ValueScheme { vsScheme = scheme, vsDeclared = None }

methodEnvBinding : MethodSchemeRow -> EnvBinding
methodEnvBinding row = EnvBinding {
  ebValue = ordinaryValueScheme row.msrScheme,
  ebMethodRow = Some row,
  ebStandalone = None,
  ebBuiltBy = None,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" true) (mem "TcEnv" true) (mem "dynFor" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodSchemeRow" true) (mem "CDeclared" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodRowCanCarry" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "Expr" true) (mem "Ident" true) (mem "Ns" true) (mem "TyConOrigin" true) (mem "mkIdent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spInsert" false) (mem "spLookup" false))))
(DTypeSig true "bindingDeclared" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "bindingDeclared" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsDeclared"))))
(DTypeSig true "lookupBinding" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "EnvBinding")))))
(DFunDef false "lookupBinding" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")))
(DTypeSig true "lookupVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme")))))
(DFunDef false "lookupVar" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EVar "None")) (EVar "n")))))
(DTypeSig true "lookupMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))))
(DFunDef false "lookupMethodRow" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "n"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebMethodRow"))))
(DTypeSig true "lookupCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtor" ((PVar "env") (PVar "origin") (PVar "n")) (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")))
(DTypeSig true "lookupCtorIdent" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtorIdent" ((PVar "env") (PVar "ident") (PVar "n")) (EApp (EApp (EApp (EVar "spLookup") (EVar "ident")) (EVar "n")) (EFieldAccess (EVar "env") "teCtors")))
(DTypeSig true "extendVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendVar" ((PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendVars" ((PVar "env") (PVar "vars")) (EApp (EApp (EVar "extendBindings") (EVar "env")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ordinaryEnvBinding") (EVar "s"))))) (EVar "vars"))))
(DTypeSig true "extendMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "MethodSchemeRow") (TyCon "TcEnv")))))
(DFunDef false "extendMethodRow" ((PVar "env") (PVar "n") (PVar "row")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "methodEnvBinding") (EVar "row"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendMethodRows" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyCon "TcEnv"))))
(DFunDef false "extendMethodRows" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendMethodRows" ((PVar "env") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "env2") (EIf (EApp (EVar "methodRowCanCarry") (EVar "row")) (EApp (EApp (EApp (EVar "extendMethodRow") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EVar "row")) (EApp (EApp (EApp (EVar "extendVar") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EFieldAccess (EVar "row") "msrScheme")))) (DoExpr (EApp (EApp (EVar "extendMethodRows") (EVar "env2")) (EVar "rest")))))
(DTypeSig true "extendBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EnvBinding"))) (TyCon "TcEnv"))))
(DFunDef false "extendBindings" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendBindings" ((PVar "env") (PVar "bindings")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EVar "omFromPairs") (EVar "bindings")) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "lookupStandaloneValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ValueScheme")))))
(DFunDef false "lookupStandaloneValue" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebStandalone"))))
(DTypeSig true "hasImportDefiner" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasImportDefiner" ((PVar "mctx") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "bindingWithStandalone" (TyFun (TyCon "EnvBinding") (TyFun (TyCon "ValueScheme") (TyCon "EnvBinding"))))
(DFunDef false "bindingWithStandalone" ((PVar "binding") (PVar "source")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EFieldAccess (EVar "binding") "ebValue")) (fa "ebMethodRow" (EFieldAccess (EVar "binding") "ebMethodRow")) (fa "ebStandalone" (EApp (EVar "Some") (EVar "source"))) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig true "extendTermBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendTermBindings" ((PVar "env") (PVar "bindings")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "scheme"))) (EApp (EApp (EVar "extendBindings") (EVar "acc")) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "bindingWithStandalone") (EApp (EVar "ordinaryEnvBinding") (EVar "scheme"))) (EApp (EVar "ordinaryValueScheme") (EVar "scheme")))))))) (EVar "env")) (EVar "bindings")))
(DTypeSig true "extendLocalVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendLocalVar" ((PVar "env") (PVar "n") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EVar "AParam")) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig false "extendLocalAs" (TyFun (TyCon "AlphaBinder") (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalAs" ((PVar "binder") (PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))) (fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EVar "binder")) (EFieldAccess (EVar "env") "teAlphaLets"))) (fa "teIsLocal" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "True")) (EFieldAccess (EVar "env") "teIsLocal"))))))
(DTypeSig true "extendLocalLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "Expr") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalLet" ((PVar "env") (PVar "n") (PVar "s") (PVar "rhs")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig true "extendLocalVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendLocalVars" ((PVar "env") (PVar "vars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "n") (PVar "s"))) (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "acc")) (EVar "n")) (EVar "s")))) (EVar "env")) (EVar "vars")))
(DTypeSig true "builtBy" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "BinderId") (TyCon "Ident"))) (TyCon "TcEnv"))))
(DFunDef false "builtBy" ((PVar "env") (PTuple (PVar "n") (PVar "built"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ERecordUpdate (EVar "binding") ((fa "ebBuiltBy" (EApp (EVar "Some") (EVar "built")))))) (EFieldAccess (EVar "env") "teVars")))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig true "lookupBuiltBy" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))
(DFunDef false "lookupBuiltBy" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebBuiltBy"))))
(DTypeSig true "lookupLocalFlag" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lookupLocalFlag" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "env") "teIsLocal")))
(DTypeSig true "addCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))))
(DFunDef false "addCtor" ((PVar "env") (PVar "origin") (PVar "owner") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teCtors" (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")) (EVar "owner")) (EVar "s")) (EFieldAccess (EVar "env") "teCtors"))))))
(DTypeSig true "withCtors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyCon "TcEnv"))))
(DFunDef false "withCtors" ((PVar "mctx") (PVar "cs")) (ERecordCreate "TcEnv" ((fa "teVars" (EVar "omEmpty")) (fa "teCtors" (EVar "cs")) (fa "teAlphaLets" (EListLit)) (fa "teIsLocal" (EVar "omEmpty")) (fa "teCopiedBase" (EVar "None")) (fa "teDyn" (EApp (EVar "dynFor") (EVar "mctx"))))))
(DTypeSig true "seedAlphaLets" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "seedAlphaLets" ((PVar "env") (PVar "n") (PVar "rhs")) (ERecordUpdate (EVar "env") ((fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EFieldAccess (EVar "env") "teAlphaLets"))))))
(DTypeSig true "envAlphaLets" (TyFun (TyCon "TcEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))))
(DFunDef false "envAlphaLets" ((PVar "env")) (EFieldAccess (EVar "env") "teAlphaLets"))
(DTypeSig true "envVarType" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "envVarType" ((PVar "env") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x"))) (ELam ((PVar "b")) (EMatch (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme") (arm (PCon "Forall" (PList) (PList) (PList) PWild PWild (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "lookupRecordByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo")))))
(DFunDef false "lookupRecordByName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "spLookup") (EVar "None")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "lookupHeadRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "lookupHeadRecord" ((PVar "mctx") (PVar "name") (PVar "origin")) (EApp (EApp (EApp (EVar "spLookup") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "name"))) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "legacyMethodSchemes" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))
(DFunDef false "legacyMethodSchemes" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EVar "row") "msrName") (EFieldAccess (EVar "row") "msrScheme")))) (EVar "rows")))
(DTypeSig true "ordinaryEnvBinding" (TyFun (TyCon "Scheme") (TyCon "EnvBinding")))
(DFunDef false "ordinaryEnvBinding" ((PVar "scheme")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EVar "scheme"))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig false "ordinaryValueScheme" (TyFun (TyCon "Scheme") (TyCon "ValueScheme")))
(DFunDef false "ordinaryValueScheme" ((PVar "scheme")) (ERecordCreate "ValueScheme" ((fa "vsScheme" (EVar "scheme")) (fa "vsDeclared" (EVar "None")))))
(DTypeSig false "methodEnvBinding" (TyFun (TyCon "MethodSchemeRow") (TyCon "EnvBinding")))
(DFunDef false "methodEnvBinding" ((PVar "row")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EFieldAccess (EVar "row") "msrScheme"))) (fa "ebMethodRow" (EApp (EVar "Some") (EVar "row"))) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" true) (mem "TcEnv" true) (mem "dynFor" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodSchemeRow" true) (mem "CDeclared" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodRowCanCarry" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "Expr" true) (mem "Ident" true) (mem "Ns" true) (mem "TyConOrigin" true) (mem "mkIdent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spInsert" false) (mem "spLookup" false))))
(DTypeSig true "bindingDeclared" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "bindingDeclared" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsDeclared"))))
(DTypeSig true "lookupBinding" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "EnvBinding")))))
(DFunDef false "lookupBinding" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")))
(DTypeSig true "lookupVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme")))))
(DFunDef false "lookupVar" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EVar "None")) (EVar "n")))))
(DTypeSig true "lookupMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))))
(DFunDef false "lookupMethodRow" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "n"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebMethodRow"))))
(DTypeSig true "lookupCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtor" ((PVar "env") (PVar "origin") (PVar "n")) (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")))
(DTypeSig true "lookupCtorIdent" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtorIdent" ((PVar "env") (PVar "ident") (PVar "n")) (EApp (EApp (EApp (EVar "spLookup") (EVar "ident")) (EVar "n")) (EFieldAccess (EVar "env") "teCtors")))
(DTypeSig true "extendVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendVar" ((PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendVars" ((PVar "env") (PVar "vars")) (EApp (EApp (EVar "extendBindings") (EVar "env")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ordinaryEnvBinding") (EVar "s"))))) (EVar "vars"))))
(DTypeSig true "extendMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "MethodSchemeRow") (TyCon "TcEnv")))))
(DFunDef false "extendMethodRow" ((PVar "env") (PVar "n") (PVar "row")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "methodEnvBinding") (EVar "row"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendMethodRows" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyCon "TcEnv"))))
(DFunDef false "extendMethodRows" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendMethodRows" ((PVar "env") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "env2") (EIf (EApp (EVar "methodRowCanCarry") (EVar "row")) (EApp (EApp (EApp (EVar "extendMethodRow") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EVar "row")) (EApp (EApp (EApp (EVar "extendVar") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EFieldAccess (EVar "row") "msrScheme")))) (DoExpr (EApp (EApp (EVar "extendMethodRows") (EVar "env2")) (EVar "rest")))))
(DTypeSig true "extendBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EnvBinding"))) (TyCon "TcEnv"))))
(DFunDef false "extendBindings" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendBindings" ((PVar "env") (PVar "bindings")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EVar "omFromPairs") (EVar "bindings")) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "lookupStandaloneValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ValueScheme")))))
(DFunDef false "lookupStandaloneValue" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebStandalone"))))
(DTypeSig true "hasImportDefiner" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasImportDefiner" ((PVar "mctx") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "bindingWithStandalone" (TyFun (TyCon "EnvBinding") (TyFun (TyCon "ValueScheme") (TyCon "EnvBinding"))))
(DFunDef false "bindingWithStandalone" ((PVar "binding") (PVar "source")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EFieldAccess (EVar "binding") "ebValue")) (fa "ebMethodRow" (EFieldAccess (EVar "binding") "ebMethodRow")) (fa "ebStandalone" (EApp (EVar "Some") (EVar "source"))) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig true "extendTermBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendTermBindings" ((PVar "env") (PVar "bindings")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "scheme"))) (EApp (EApp (EVar "extendBindings") (EVar "acc")) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "bindingWithStandalone") (EApp (EVar "ordinaryEnvBinding") (EVar "scheme"))) (EApp (EVar "ordinaryValueScheme") (EVar "scheme")))))))) (EVar "env")) (EVar "bindings")))
(DTypeSig true "extendLocalVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendLocalVar" ((PVar "env") (PVar "n") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EVar "AParam")) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig false "extendLocalAs" (TyFun (TyCon "AlphaBinder") (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalAs" ((PVar "binder") (PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))) (fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EVar "binder")) (EFieldAccess (EVar "env") "teAlphaLets"))) (fa "teIsLocal" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "True")) (EFieldAccess (EVar "env") "teIsLocal"))))))
(DTypeSig true "extendLocalLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "Expr") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalLet" ((PVar "env") (PVar "n") (PVar "s") (PVar "rhs")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig true "extendLocalVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendLocalVars" ((PVar "env") (PVar "vars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "n") (PVar "s"))) (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "acc")) (EVar "n")) (EVar "s")))) (EVar "env")) (EVar "vars")))
(DTypeSig true "builtBy" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "BinderId") (TyCon "Ident"))) (TyCon "TcEnv"))))
(DFunDef false "builtBy" ((PVar "env") (PTuple (PVar "n") (PVar "built"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ERecordUpdate (EVar "binding") ((fa "ebBuiltBy" (EApp (EVar "Some") (EVar "built")))))) (EFieldAccess (EVar "env") "teVars")))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig true "lookupBuiltBy" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))
(DFunDef false "lookupBuiltBy" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebBuiltBy"))))
(DTypeSig true "lookupLocalFlag" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lookupLocalFlag" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "env") "teIsLocal")))
(DTypeSig true "addCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))))
(DFunDef false "addCtor" ((PVar "env") (PVar "origin") (PVar "owner") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teCtors" (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")) (EVar "owner")) (EVar "s")) (EFieldAccess (EVar "env") "teCtors"))))))
(DTypeSig true "withCtors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyCon "TcEnv"))))
(DFunDef false "withCtors" ((PVar "mctx") (PVar "cs")) (ERecordCreate "TcEnv" ((fa "teVars" (EVar "omEmpty")) (fa "teCtors" (EVar "cs")) (fa "teAlphaLets" (EListLit)) (fa "teIsLocal" (EVar "omEmpty")) (fa "teCopiedBase" (EVar "None")) (fa "teDyn" (EApp (EVar "dynFor") (EVar "mctx"))))))
(DTypeSig true "seedAlphaLets" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "seedAlphaLets" ((PVar "env") (PVar "n") (PVar "rhs")) (ERecordUpdate (EVar "env") ((fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EFieldAccess (EVar "env") "teAlphaLets"))))))
(DTypeSig true "envAlphaLets" (TyFun (TyCon "TcEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))))
(DFunDef false "envAlphaLets" ((PVar "env")) (EFieldAccess (EVar "env") "teAlphaLets"))
(DTypeSig true "envVarType" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "envVarType" ((PVar "env") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x"))) (ELam ((PVar "b")) (EMatch (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme") (arm (PCon "Forall" (PList) (PList) (PList) PWild PWild (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "lookupRecordByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo")))))
(DFunDef false "lookupRecordByName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "spLookup") (EVar "None")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "lookupHeadRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "lookupHeadRecord" ((PVar "mctx") (PVar "name") (PVar "origin")) (EApp (EApp (EApp (EVar "spLookup") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "name"))) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "legacyMethodSchemes" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))
(DFunDef false "legacyMethodSchemes" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EVar "row") "msrName") (EFieldAccess (EVar "row") "msrScheme")))) (EVar "rows")))
(DTypeSig true "ordinaryEnvBinding" (TyFun (TyCon "Scheme") (TyCon "EnvBinding")))
(DFunDef false "ordinaryEnvBinding" ((PVar "scheme")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EVar "scheme"))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig false "ordinaryValueScheme" (TyFun (TyCon "Scheme") (TyCon "ValueScheme")))
(DFunDef false "ordinaryValueScheme" ((PVar "scheme")) (ERecordCreate "ValueScheme" ((fa "vsScheme" (EVar "scheme")) (fa "vsDeclared" (EVar "None")))))
(DTypeSig false "methodEnvBinding" (TyFun (TyCon "MethodSchemeRow") (TyCon "EnvBinding")))
(DFunDef false "methodEnvBinding" ((PVar "row")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EFieldAccess (EVar "row") "msrScheme"))) (fa "ebMethodRow" (EApp (EVar "Some") (EVar "row"))) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
