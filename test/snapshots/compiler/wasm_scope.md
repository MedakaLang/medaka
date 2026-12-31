# META
source_lines=96
stages=DESUGAR,MARK
# SOURCE
-- The names in scope at a point of a body, and what each denotes there.

import frontend.ast.{Pat(..), BinderId(..)}
import ir.core_ir.{CBind(..)}
import ir.core_walk as CW
import types.runtime_types.{binderOrdinal}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omRestrict
}

-- The lexical scope of a function body: each visible local name mapped to what it
-- denotes.  An indexed map rather than a list, so a variable read costs one lookup
-- however many locals precede it.  An inner binding of a name replaces the outer
-- one in the inner scope only: the outer scope keeps its own map, so leaving the
-- inner scope restores the outer binding without any explicit unwinding.
export type Env = OrdMap EnvRef

-- what a name denotes inside `env`
public export data EnvRef =
  | NotLocal
  | LocalUnstamped
  | LocalBinder String
  | LocalSynthetic Int
  -- a binder whose value is a closure of the lifted function of that name and that
  -- many parameters
  | LocalFunction String String Int

export
envEmpty : Env
envEmpty = omEmpty

-- [env] extended with the stamped binder [x]
export
envBind : String -> BinderId -> Env -> Env
envBind x bid env =
  omInsert x (LocalBinder (intToString (binderOrdinal bid))) env

-- [env] extended with the stamped binder [x] of a closure of [symbol], which takes
-- [arity] parameters
export
envBindFunction : String -> BinderId -> String -> Int -> Env -> Env
envBindFunction x bid symbol arity env =
  omInsert x (LocalFunction (intToString (binderOrdinal bid)) symbol arity) env

-- [env] extended with [x] as a local no binder row describes: a compiler-minted
-- local, or a lifted body's synthetic parameter
export
envBindUnstamped : String -> Env -> Env
envBindUnstamped x env = omInsert x LocalUnstamped env

export
envHas : String -> Env -> Bool
envHas = omHasKey

export
envLookup : String -> Env -> EnvRef
envLookup x env = optionOr NotLocal (omLookup x env)

-- [base] extended with a function's plain parameters; a wildcard or a
-- destructuring parameter binds nothing here (its variables are bound by the
-- clause's pattern code)
export
paramEnvOver : List Pat -> Env -> Env
paramEnvOver pats base = fold (acc p => paramBind p acc) base pats

export
paramEnv : List Pat -> Env
paramEnv pats = paramEnvOver pats envEmpty

paramBind : Pat -> Env -> Env
paramBind (PVar x _ bid) env = envBind x bid env
paramBind _ env = env

-- the part of [env] a lifted body captures: the binders behind [names], stamps kept
export
envRestrict : List String -> Env -> Env
envRestrict = omRestrict

-- [env] with each of [names] bound as an unstamped local where it is not bound yet
export
envExtendUnstamped : List String -> Env -> Env
envExtendUnstamped names env =
  fold (acc x => if envHas x acc then acc else envBindUnstamped x acc) env names

-- [env] extended with every variable [pat] binds
export
envBindPat : Pat -> Env -> Env
envBindPat pat env =
  fold (acc b => envBind (fst b) (snd b) acc) env (CW.patBinderIds pat)

envBindGroup : CBind -> Env -> Env
envBindGroup (CBind name _ _ bid) env = envBind name bid env

export
envBindGroups : List CBind -> Env -> Env
envBindGroups binds env = fold (acc g => envBindGroup g acc) env binds
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "BinderId" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("types" "runtime_types") ((mem "binderOrdinal" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omRestrict" false))))
(DTypeAlias true "Env" () (TyApp (TyCon "OrdMap") (TyCon "EnvRef")))
(DData Public "EnvRef" () ((variant "NotLocal" (ConPos)) (variant "LocalUnstamped" (ConPos)) (variant "LocalBinder" (ConPos (TyCon "String"))) (variant "LocalSynthetic" (ConPos (TyCon "Int"))) (variant "LocalFunction" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "envEmpty" (TyCon "Env"))
(DFunDef false "envEmpty" () (EVar "omEmpty"))
(DTypeSig true "envBind" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "envBind" ((PVar "x") (PVar "bid") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "LocalBinder") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid"))))) (EVar "env")))
(DTypeSig true "envBindFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyCon "Env")))))))
(DFunDef false "envBindFunction" ((PVar "x") (PVar "bid") (PVar "symbol") (PVar "arity") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "LocalFunction") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "symbol")) (EVar "arity"))) (EVar "env")))
(DTypeSig true "envBindUnstamped" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindUnstamped" ((PVar "x") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "LocalUnstamped")) (EVar "env")))
(DTypeSig true "envHas" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Bool"))))
(DFunDef false "envHas" () (EVar "omHasKey"))
(DTypeSig true "envLookup" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "EnvRef"))))
(DFunDef false "envLookup" ((PVar "x") (PVar "env")) (EApp (EApp (EVar "optionOr") (EVar "NotLocal")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env"))))
(DTypeSig true "paramEnvOver" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramEnvOver" ((PVar "pats") (PVar "base")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "paramBind") (EVar "p")) (EVar "acc")))) (EVar "base")) (EVar "pats")))
(DTypeSig true "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Env")))
(DFunDef false "paramEnv" ((PVar "pats")) (EApp (EApp (EVar "paramEnvOver") (EVar "pats")) (EVar "envEmpty")))
(DTypeSig false "paramBind" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramBind" ((PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))
(DFunDef false "paramBind" (PWild (PVar "env")) (EVar "env"))
(DTypeSig true "envRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envRestrict" () (EVar "omRestrict"))
(DTypeSig true "envExtendUnstamped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envExtendUnstamped" ((PVar "names") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "acc")) (EVar "acc") (EApp (EApp (EVar "envBindUnstamped") (EVar "x")) (EVar "acc"))))) (EVar "env")) (EVar "names")))
(DTypeSig true "envBindPat" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindPat" ((PVar "pat") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "envBind") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "snd") (EVar "b"))) (EVar "acc")))) (EVar "env")) (EApp (EVar "CW.patBinderIds") (EVar "pat"))))
(DTypeSig false "envBindGroup" (TyFun (TyCon "CBind") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroup" ((PCon "CBind" (PVar "name") PWild PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "name")) (EVar "bid")) (EVar "env")))
(DTypeSig true "envBindGroups" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroups" ((PVar "binds") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "g")) (EApp (EApp (EVar "envBindGroup") (EVar "g")) (EVar "acc")))) (EVar "env")) (EVar "binds")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "BinderId" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("types" "runtime_types") ((mem "binderOrdinal" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omRestrict" false))))
(DTypeAlias true "Env" () (TyApp (TyCon "OrdMap") (TyCon "EnvRef")))
(DData Public "EnvRef" () ((variant "NotLocal" (ConPos)) (variant "LocalUnstamped" (ConPos)) (variant "LocalBinder" (ConPos (TyCon "String"))) (variant "LocalSynthetic" (ConPos (TyCon "Int"))) (variant "LocalFunction" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "envEmpty" (TyCon "Env"))
(DFunDef false "envEmpty" () (EVar "omEmpty"))
(DTypeSig true "envBind" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "envBind" ((PVar "x") (PVar "bid") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "LocalBinder") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid"))))) (EVar "env")))
(DTypeSig true "envBindFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyCon "Env")))))))
(DFunDef false "envBindFunction" ((PVar "x") (PVar "bid") (PVar "symbol") (PVar "arity") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "LocalFunction") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "symbol")) (EVar "arity"))) (EVar "env")))
(DTypeSig true "envBindUnstamped" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindUnstamped" ((PVar "x") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "LocalUnstamped")) (EVar "env")))
(DTypeSig true "envHas" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Bool"))))
(DFunDef false "envHas" () (EVar "omHasKey"))
(DTypeSig true "envLookup" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "EnvRef"))))
(DFunDef false "envLookup" ((PVar "x") (PVar "env")) (EApp (EApp (EVar "optionOr") (EVar "NotLocal")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env"))))
(DTypeSig true "paramEnvOver" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramEnvOver" ((PVar "pats") (PVar "base")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "paramBind") (EVar "p")) (EVar "acc")))) (EVar "base")) (EVar "pats")))
(DTypeSig true "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Env")))
(DFunDef false "paramEnv" ((PVar "pats")) (EApp (EApp (EVar "paramEnvOver") (EVar "pats")) (EVar "envEmpty")))
(DTypeSig false "paramBind" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramBind" ((PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))
(DFunDef false "paramBind" (PWild (PVar "env")) (EVar "env"))
(DTypeSig true "envRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envRestrict" () (EVar "omRestrict"))
(DTypeSig true "envExtendUnstamped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envExtendUnstamped" ((PVar "names") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "acc")) (EVar "acc") (EApp (EApp (EVar "envBindUnstamped") (EVar "x")) (EVar "acc"))))) (EVar "env")) (EVar "names")))
(DTypeSig true "envBindPat" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindPat" ((PVar "pat") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "envBind") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "snd") (EVar "b"))) (EVar "acc")))) (EVar "env")) (EApp (EVar "CW.patBinderIds") (EVar "pat"))))
(DTypeSig false "envBindGroup" (TyFun (TyCon "CBind") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroup" ((PCon "CBind" (PVar "name") PWild PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "name")) (EVar "bid")) (EVar "env")))
(DTypeSig true "envBindGroups" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroups" ((PVar "binds") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "g")) (EApp (EApp (EVar "envBindGroup") (EVar "g")) (EVar "acc")))) (EVar "env")) (EVar "binds")))
