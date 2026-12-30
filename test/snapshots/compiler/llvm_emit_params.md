# META
source_lines=219
stages=DESUGAR,MARK
# SOURCE
-- The parameters of a define: their LLVM declarations, their names, and the
-- environment that binds a clause's patterns to them.

import backend.emit_support.{labelFallthrough}
import backend.llvm_emit_shapes.{listContains}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{freshLocal}
import backend.llvm_emit_types.{LTy(..), dedupS}
import backend.llvm_symbols.{LlvmParam(..)}
import frontend.ast.{Pat(..), Addr(..), isTaggedFixedHead}
import ir.core_ir.{CExpr(..), CArm(..)}
import ir.match_tree.{canonPat}
import support.ordmap.{OrdMap, omInsert, omEmpty}

-- the PVar names bound at the self-fn positions, taken from the FIRST clause that
-- binds a plain variable there (impl callback params are PVars across clauses; a
-- non-PVar position contributes no name and is simply not typed specially).
export
selfFnParamNames : List (List Pat, CExpr) -> List Int -> List String
selfFnParamNames clauses positions =
  dedupS (concatMapClausePVars clauses positions)

concatMapClausePVars : List (List Pat, CExpr) -> List Int -> List String
concatMapClausePVars [] _ = []
concatMapClausePVars ((pats, _) :: rest) positions =
  pvarsAtPositions pats positions 0 ++ concatMapClausePVars rest positions

pvarsAtPositions : List Pat -> List Int -> Int -> List String
pvarsAtPositions [] _ _ = []
pvarsAtPositions ((PVar x _ _) :: rest) positions i
  | listContains positions i = x :: pvarsAtPositions rest positions (i + 1)
  | otherwise = pvarsAtPositions rest positions (i + 1)
pvarsAtPositions (_ :: rest) positions i =
  pvarsAtPositions rest positions (i + 1)

-- the lifted impl fn's positional parameters `i64 %arg<i>` … `i64 %arg<n-1>`
-- (arity words), none for a nullary return-position impl.
export
implParamDecls : Int -> Int -> List LlvmParam
implParamDecls n i
  | i >= n = []
  | otherwise = argParam i :: implParamDecls n (i + 1)

export
argParam : Int -> LlvmParam
argParam i = LlvmParam "i64" ("%arg" ++ intToString i)

-- a lifted define's leading closure-cell parameter
export
closParam : LlvmParam
closParam = LlvmParam "i64" "%clos"

-- The name a clause group's parameter `i` is bound to while its patterns are
-- tested.  A lifted lambda's captures share the environment with these names, so
-- the prefix is one no source binder can spell.
export
clauseParamName : Int -> String
clauseParamName i = clauseParamPrefix ++ intToString i

export
clauseParamPrefix : String
clauseParamPrefix = "$a"

-- bind each positional param to its `%argK` operand under its synthetic name
-- (the names the synthetic scrutinee CVars reference).
export
implParamEnv : Int -> Int -> OrdMap (String, LTy)
implParamEnv n i
  | i >= n = omEmpty
  | otherwise =
    omInsert
      (clauseParamName i)
      ("%arg" ++ intToString i, LTInt)
      (implParamEnv n (i + 1))

-- map an impl head tag name to its static LTy for use in param typing.
-- Known primitives → their type (a fixed-width `U8`/`U16`/`U32`/`I32` is an Int
-- word, a `U64` or `I64` its boxed cell);
-- everything else (ADT, List, Array, tuples, …) → LTCon.
export
tagToLTy : String -> LTy
tagToLTy "String" = LTStr
tagToLTy "Int" = LTInt
tagToLTy "Float" = LTFloat
tagToLTy "Bool" = LTBool
tagToLTy "Char" = LTChar
tagToLTy "U64" = LTU64
tagToLTy "I64" = LTI64
tagToLTy t = if isTaggedFixedHead t then LTInt else LTCon

-- like implParamEnv, but types param `i` as `tagToLTy tag` when `i ∈ positions`
-- (the receiver-type positions from CImplTagged), otherwise LTInt.
-- This lets `append xs ys = xs ++ ys` in impl Semigroup (List a) emit xs/ys as
-- LTCon → mdk_list_append, and in impl Semigroup String emit them as LTStr →
-- mdk_string_append — without touching emitBin.
export
implParamEnvByPos : String -> List Int -> Int -> Int -> OrdMap (String, LTy)
implParamEnvByPos tag positions n i0 = go i0
  where
    go i
      | i >= n = omEmpty
    go i =
      let ty = if listContains positions i then tagToLTy tag else LTInt
      omInsert (clauseParamName i) ("%arg" ++ intToString i, ty) (go (i + 1))

-- build a LTy list of length n, typed as tagToLTy tag at positions ∈ positions,
-- LTInt elsewhere.
export
patPosTys : String -> List Int -> Int -> Int -> List LTy
patPosTys tag positions n i0 = go i0
  where
    go i
      | i >= n = []
      | otherwise =
        let ty = if listContains positions i then tagToLTy tag else LTInt
        ty :: go (i + 1)

-- bind PVar params to their %argK operands at the given LTy list.
export
paramEnvByPos : List Pat -> List LTy -> Int -> OrdMap (String, LTy)
paramEnvByPos [] _ _ = omEmpty
paramEnvByPos ((PVar x _ _) :: rest) (ty :: tys) i =
  omInsert x ("%arg" ++ intToString i, ty) (paramEnvByPos rest tys (i + 1))
paramEnvByPos ((PVar x _ _) :: rest) [] i =
  omInsert x ("%arg" ++ intToString i, LTInt) (paramEnvByPos rest [] (i + 1))
paramEnvByPos _ _ _ = omEmpty

-- label a clause's fall-through sentinels with the block to resume at.  An EMPTY
-- label means "no next clause" and no site to report (an impl method's last
-- clause): leave the sentinels BARE so emitFallthrough lowers them to the
-- unlocated non-exhaustive abort.
export
ftClause : String -> (List Pat, CExpr) -> (List Pat, CExpr)
ftClause "" c = c
ftClause lbl (pats, body) = (pats, labelFallthrough body lbl)

-- the next clause's entry label: the outer fallthrough when this is the last
-- clause, else a fresh clause block label.
export
chainNextLabel : Emit -> List (List Pat, CExpr) -> String -> String
chainNextLabel _ [] outer = outer
chainNextLabel e _ _ = "clause" ++ intToString (freshLocal e)

-- the synthetic scrutinee components of a group: `[a0, a1, …]`.  Emitted through
-- `emitArgs`, so each resolves to the param's operand word — `%argK` for an
-- ordinary define, the loop-head reload register under TRMC.
export
implScrutVars : Int -> Int -> List CExpr
implScrutVars n i
  | i >= n = []
  | otherwise = CVar (clauseParamName i) AGlobal :: implScrutVars n (i + 1)

-- One match arm per clause.  Two or more parameters are a `PTuple` because `CArm`
-- holds one `Pat`; `bindArm` binds its elements to the parameter words.
export
clauseArm : Int -> (List Pat, CExpr) -> CArm
clauseArm 1 (pats, body) = CArm (headPat pats) [] body
clauseArm _ (pats, body) = CArm (PTuple pats) [] body

-- One matrix row per clause, a column for each parameter, canonicalised as
-- `cInitialRows` does a match arm's; the index is the clause's position.  The arm
-- keeps the patterns as written (`clauseArm`).
export
implRows : List (List Pat, CExpr) -> Int -> List (List Pat, Int)
implRows [] _ = []
implRows ((pats, _) :: rest) i = (map canonPat pats, i) :: implRows rest (i + 1)

headPat : List Pat -> Pat
headPat (p :: _) = p
headPat [] = PWild

-- like implParamEnv, but types each synthetic `$aK` scrutinee param from the fn's
-- inferred signature param types (FnSig ts) instead of defaulting to LTInt.
-- Params past the signature length (or with no sig) fall back to LTInt.
export
implParamEnvTyped : Int -> List LTy -> Int -> OrdMap (String, LTy)
implParamEnvTyped n _ i
  | i >= n = omEmpty
implParamEnvTyped n (ty :: tys) i =
  omInsert
    (clauseParamName i)
    ("%arg" ++ intToString i, ty)
    (implParamEnvTyped n tys (i + 1))
implParamEnvTyped n [] i =
  omInsert
    (clauseParamName i)
    ("%arg" ++ intToString i, LTInt)
    (implParamEnvTyped n [] (i + 1))

-- A `PWild` param binds no name but still occupies an ABI slot: emit the `%argN`
-- word (unused in the body) exactly as a `PVar` would, so positional %argN indexing
-- stays aligned.  These `PWild` arms are kept SYMMETRIC with `paramEnv`'s (the two
-- are always used as a pair); every `paramDecls` caller is `allPVar`-gated
-- (`emitFn`, `emitRecLam`), so a `PWild` never actually reaches here — a wildcard
-- outer param routes through `emitMultiClauseFn` — but keeping the arms avoids a
-- spurious catch-all panic if a future caller drops that gate.
export
paramDecls : List Pat -> Int -> List LlvmParam
paramDecls [] _ = []
paramDecls ((PVar _ _ _) :: rest) i = argParam i :: paramDecls rest (i + 1)
paramDecls (PWild :: rest) i = argParam i :: paramDecls rest (i + 1)
paramDecls _ _ = panic "llvm: function parameters must be plain variables"

-- bind each parameter to %argN at its inferred static type (every param is an i64
-- word at the ABI; the type only drives int-vs-float instruction selection).
export
paramEnv : List Pat -> List LTy -> Int -> OrdMap (String, LTy)
paramEnv [] _ _ = omEmpty
paramEnv ((PVar x _ _) :: rest) (ty :: tys) i =
  omInsert x ("%arg" ++ intToString i, ty) (paramEnv rest tys (i + 1))
paramEnv ((PVar x _ _) :: rest) [] i =
  omInsert x ("%arg" ++ intToString i, LTInt) (paramEnv rest [] (i + 1))
-- A `PWild` param binds no name: contribute NO env entry, but still consume its
-- type slot and advance the %argN index so later `PVar` params keep their positions
-- (#671 — a wildcard outer param on a closure-returning fn reached here through
-- `isFloatClosureBody`; the missing arm was the emitter panic).
paramEnv (PWild :: rest) (_ :: tys) i = paramEnv rest tys (i + 1)
paramEnv (PWild :: rest) [] i = paramEnv rest [] (i + 1)
paramEnv _ _ _ = panic "llvm: function parameters must be plain variables"
# DESUGAR
(DUse false (UseGroup ("backend" "emit_support") ((mem "labelFallthrough" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "listContains" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "dedupS" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmParam" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Addr" true) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "canonPat" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omEmpty" false))))
(DTypeSig true "selfFnParamNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selfFnParamNames" ((PVar "clauses") (PVar "positions")) (EApp (EVar "dedupS") (EApp (EApp (EVar "concatMapClausePVars") (EVar "clauses")) (EVar "positions"))))
(DTypeSig false "concatMapClausePVars" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "concatMapClausePVars" ((PList) PWild) (EListLit))
(DFunDef false "concatMapClausePVars" ((PCons (PTuple (PVar "pats") PWild) (PVar "rest")) (PVar "positions")) (EBinOp "++" (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "pats")) (EVar "positions")) (ELit (LInt 0))) (EApp (EApp (EVar "concatMapClausePVars") (EVar "rest")) (EVar "positions"))))
(DTypeSig false "pvarsAtPositions" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "pvarsAtPositions" ((PList) PWild PWild) (EListLit))
(DFunDef false "pvarsAtPositions" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PVar "positions") (PVar "i")) (EIf (EApp (EApp (EVar "listContains") (EVar "positions")) (EVar "i")) (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "rest")) (EVar "positions")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "rest")) (EVar "positions")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pvarsAtPositions" ((PCons PWild (PVar "rest")) (PVar "positions") (PVar "i")) (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "rest")) (EVar "positions")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig true "implParamDecls" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "implParamDecls" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "argParam") (EVar "i")) (EApp (EApp (EVar "implParamDecls") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "argParam" (TyFun (TyCon "Int") (TyCon "LlvmParam")))
(DFunDef false "argParam" ((PVar "i")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))))
(DTypeSig true "closParam" (TyCon "LlvmParam"))
(DFunDef false "closParam" () (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (ELit (LString "%clos"))))
(DTypeSig true "clauseParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "clauseParamName" ((PVar "i")) (EBinOp "++" (EVar "clauseParamPrefix") (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "clauseParamPrefix" (TyCon "String"))
(DFunDef false "clauseParamPrefix" () (ELit (LString "$a")))
(DTypeSig true "implParamEnv" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "implParamEnv" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EVar "implParamEnv") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "tagToLTy" (TyFun (TyCon "String") (TyCon "LTy")))
(DFunDef false "tagToLTy" ((PLit (LString "String"))) (EVar "LTStr"))
(DFunDef false "tagToLTy" ((PLit (LString "Int"))) (EVar "LTInt"))
(DFunDef false "tagToLTy" ((PLit (LString "Float"))) (EVar "LTFloat"))
(DFunDef false "tagToLTy" ((PLit (LString "Bool"))) (EVar "LTBool"))
(DFunDef false "tagToLTy" ((PLit (LString "Char"))) (EVar "LTChar"))
(DFunDef false "tagToLTy" ((PLit (LString "U64"))) (EVar "LTU64"))
(DFunDef false "tagToLTy" ((PLit (LString "I64"))) (EVar "LTI64"))
(DFunDef false "tagToLTy" ((PVar "t")) (EIf (EApp (EVar "isTaggedFixedHead") (EVar "t")) (EVar "LTInt") (EVar "LTCon")))
(DTypeSig true "implParamEnvByPos" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "implParamEnvByPos" ((PVar "tag") (PVar "positions") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "i")) (EBlock (DoLet false false (PVar "ty") (EIf (EApp (EApp (EVar "listContains") (EVar "positions")) (EVar "i")) (EApp (EVar "tagToLTy") (EVar "tag")) (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "patPosTys" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LTy")))))))
(DFunDef false "patPosTys" ((PVar "tag") (PVar "positions") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ty") (EIf (EApp (EApp (EVar "listContains") (EVar "positions")) (EVar "i")) (EApp (EVar "tagToLTy") (EVar "tag")) (EVar "LTInt"))) (DoExpr (EBinOp "::" (EVar "ty") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "paramEnvByPos" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "paramEnvByPos" ((PList) PWild PWild) (EVar "omEmpty"))
(DFunDef false "paramEnvByPos" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PCons (PVar "ty") (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EApp (EApp (EVar "paramEnvByPos") (EVar "rest")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnvByPos" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PList) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EApp (EVar "paramEnvByPos") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnvByPos" (PWild PWild PWild) (EVar "omEmpty"))
(DTypeSig true "ftClause" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "ftClause" ((PLit (LString "")) (PVar "c")) (EVar "c"))
(DFunDef false "ftClause" ((PVar "lbl") (PTuple (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EApp (EApp (EVar "labelFallthrough") (EVar "body")) (EVar "lbl"))))
(DTypeSig true "chainNextLabel" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "chainNextLabel" (PWild (PList) (PVar "outer")) (EVar "outer"))
(DFunDef false "chainNextLabel" ((PVar "e") PWild PWild) (EBinOp "++" (ELit (LString "clause")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))))
(DTypeSig true "implScrutVars" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "implScrutVars" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "AGlobal")) (EApp (EApp (EVar "implScrutVars") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "clauseArm" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyCon "CArm"))))
(DFunDef false "clauseArm" ((PLit (LInt 1)) (PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "headPat") (EVar "pats"))) (EListLit)) (EVar "body")))
(DFunDef false "clauseArm" (PWild (PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "PTuple") (EVar "pats"))) (EListLit)) (EVar "body")))
(DTypeSig true "implRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "implRows" ((PList) PWild) (EListLit))
(DFunDef false "implRows" ((PCons (PTuple (PVar "pats") PWild) (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EApp (EApp (EVar "map") (EVar "canonPat")) (EVar "pats")) (EVar "i")) (EApp (EApp (EVar "implRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "headPat" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "headPat" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headPat" ((PList)) (EVar "PWild"))
(DTypeSig true "implParamEnvTyped" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "implParamEnvTyped" ((PVar "n") PWild (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "implParamEnvTyped" ((PVar "n") (PCons (PVar "ty") (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EApp (EApp (EVar "implParamEnvTyped") (EVar "n")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "implParamEnvTyped" ((PVar "n") (PList) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EApp (EVar "implParamEnvTyped") (EVar "n")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig true "paramDecls" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "paramDecls" ((PList) PWild) (EListLit))
(DFunDef false "paramDecls" ((PCons (PCon "PVar" PWild PWild PWild) (PVar "rest")) (PVar "i")) (EBinOp "::" (EApp (EVar "argParam") (EVar "i")) (EApp (EApp (EVar "paramDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramDecls" ((PCons (PCon "PWild") (PVar "rest")) (PVar "i")) (EBinOp "::" (EApp (EVar "argParam") (EVar "i")) (EApp (EApp (EVar "paramDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramDecls" (PWild PWild) (EApp (EVar "panic") (ELit (LString "llvm: function parameters must be plain variables"))))
(DTypeSig true "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "paramEnv" ((PList) PWild PWild) (EVar "omEmpty"))
(DFunDef false "paramEnv" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PCons (PVar "ty") (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnv" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PList) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnv" ((PCons (PCon "PWild") (PVar "rest")) (PCons PWild (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "paramEnv" ((PCons (PCon "PWild") (PVar "rest")) (PList) (PVar "i")) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "paramEnv" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "llvm: function parameters must be plain variables"))))
# MARK
(DUse false (UseGroup ("backend" "emit_support") ((mem "labelFallthrough" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "listContains" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "dedupS" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmParam" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Addr" true) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "canonPat" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omEmpty" false))))
(DTypeSig true "selfFnParamNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selfFnParamNames" ((PVar "clauses") (PVar "positions")) (EApp (EVar "dedupS") (EApp (EApp (EVar "concatMapClausePVars") (EVar "clauses")) (EVar "positions"))))
(DTypeSig false "concatMapClausePVars" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "concatMapClausePVars" ((PList) PWild) (EListLit))
(DFunDef false "concatMapClausePVars" ((PCons (PTuple (PVar "pats") PWild) (PVar "rest")) (PVar "positions")) (EBinOp "++" (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "pats")) (EVar "positions")) (ELit (LInt 0))) (EApp (EApp (EVar "concatMapClausePVars") (EVar "rest")) (EVar "positions"))))
(DTypeSig false "pvarsAtPositions" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "pvarsAtPositions" ((PList) PWild PWild) (EListLit))
(DFunDef false "pvarsAtPositions" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PVar "positions") (PVar "i")) (EIf (EApp (EApp (EVar "listContains") (EVar "positions")) (EVar "i")) (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "rest")) (EVar "positions")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "rest")) (EVar "positions")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pvarsAtPositions" ((PCons PWild (PVar "rest")) (PVar "positions") (PVar "i")) (EApp (EApp (EApp (EVar "pvarsAtPositions") (EVar "rest")) (EVar "positions")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig true "implParamDecls" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "implParamDecls" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "argParam") (EVar "i")) (EApp (EApp (EVar "implParamDecls") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "argParam" (TyFun (TyCon "Int") (TyCon "LlvmParam")))
(DFunDef false "argParam" ((PVar "i")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i")))))
(DTypeSig true "closParam" (TyCon "LlvmParam"))
(DFunDef false "closParam" () (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (ELit (LString "%clos"))))
(DTypeSig true "clauseParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "clauseParamName" ((PVar "i")) (EBinOp "++" (EVar "clauseParamPrefix") (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "clauseParamPrefix" (TyCon "String"))
(DFunDef false "clauseParamPrefix" () (ELit (LString "$a")))
(DTypeSig true "implParamEnv" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "implParamEnv" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EVar "implParamEnv") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "tagToLTy" (TyFun (TyCon "String") (TyCon "LTy")))
(DFunDef false "tagToLTy" ((PLit (LString "String"))) (EVar "LTStr"))
(DFunDef false "tagToLTy" ((PLit (LString "Int"))) (EVar "LTInt"))
(DFunDef false "tagToLTy" ((PLit (LString "Float"))) (EVar "LTFloat"))
(DFunDef false "tagToLTy" ((PLit (LString "Bool"))) (EVar "LTBool"))
(DFunDef false "tagToLTy" ((PLit (LString "Char"))) (EVar "LTChar"))
(DFunDef false "tagToLTy" ((PLit (LString "U64"))) (EVar "LTU64"))
(DFunDef false "tagToLTy" ((PLit (LString "I64"))) (EVar "LTI64"))
(DFunDef false "tagToLTy" ((PVar "t")) (EIf (EApp (EVar "isTaggedFixedHead") (EVar "t")) (EVar "LTInt") (EVar "LTCon")))
(DTypeSig true "implParamEnvByPos" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "implParamEnvByPos" ((PVar "tag") (PVar "positions") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "i")) (EBlock (DoLet false false (PVar "ty") (EIf (EApp (EApp (EVar "listContains") (EVar "positions")) (EVar "i")) (EApp (EVar "tagToLTy") (EVar "tag")) (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "patPosTys" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LTy")))))))
(DFunDef false "patPosTys" ((PVar "tag") (PVar "positions") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ty") (EIf (EApp (EApp (EVar "listContains") (EVar "positions")) (EVar "i")) (EApp (EVar "tagToLTy") (EVar "tag")) (EVar "LTInt"))) (DoExpr (EBinOp "::" (EVar "ty") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "paramEnvByPos" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "paramEnvByPos" ((PList) PWild PWild) (EVar "omEmpty"))
(DFunDef false "paramEnvByPos" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PCons (PVar "ty") (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EApp (EApp (EVar "paramEnvByPos") (EVar "rest")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnvByPos" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PList) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EApp (EVar "paramEnvByPos") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnvByPos" (PWild PWild PWild) (EVar "omEmpty"))
(DTypeSig true "ftClause" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "ftClause" ((PLit (LString "")) (PVar "c")) (EVar "c"))
(DFunDef false "ftClause" ((PVar "lbl") (PTuple (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EApp (EApp (EVar "labelFallthrough") (EVar "body")) (EVar "lbl"))))
(DTypeSig true "chainNextLabel" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "chainNextLabel" (PWild (PList) (PVar "outer")) (EVar "outer"))
(DFunDef false "chainNextLabel" ((PVar "e") PWild PWild) (EBinOp "++" (ELit (LString "clause")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))))
(DTypeSig true "implScrutVars" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "implScrutVars" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "AGlobal")) (EApp (EApp (EVar "implScrutVars") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "clauseArm" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyCon "CArm"))))
(DFunDef false "clauseArm" ((PLit (LInt 1)) (PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "headPat") (EVar "pats"))) (EListLit)) (EVar "body")))
(DFunDef false "clauseArm" (PWild (PTuple (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "PTuple") (EVar "pats"))) (EListLit)) (EVar "body")))
(DTypeSig true "implRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "implRows" ((PList) PWild) (EListLit))
(DFunDef false "implRows" ((PCons (PTuple (PVar "pats") PWild) (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EApp (EApp (EMethodRef "map") (EVar "canonPat")) (EVar "pats")) (EVar "i")) (EApp (EApp (EVar "implRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "headPat" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "headPat" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headPat" ((PList)) (EVar "PWild"))
(DTypeSig true "implParamEnvTyped" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "implParamEnvTyped" ((PVar "n") PWild (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "implParamEnvTyped" ((PVar "n") (PCons (PVar "ty") (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EApp (EApp (EVar "implParamEnvTyped") (EVar "n")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "implParamEnvTyped" ((PVar "n") (PList) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "clauseParamName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EApp (EVar "implParamEnvTyped") (EVar "n")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig true "paramDecls" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "paramDecls" ((PList) PWild) (EListLit))
(DFunDef false "paramDecls" ((PCons (PCon "PVar" PWild PWild PWild) (PVar "rest")) (PVar "i")) (EBinOp "::" (EApp (EVar "argParam") (EVar "i")) (EApp (EApp (EVar "paramDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramDecls" ((PCons (PCon "PWild") (PVar "rest")) (PVar "i")) (EBinOp "::" (EApp (EVar "argParam") (EVar "i")) (EApp (EApp (EVar "paramDecls") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramDecls" (PWild PWild) (EApp (EVar "panic") (ELit (LString "llvm: function parameters must be plain variables"))))
(DTypeSig true "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "LTy")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "paramEnv" ((PList) PWild PWild) (EVar "omEmpty"))
(DFunDef false "paramEnv" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PCons (PVar "ty") (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "ty"))) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnv" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest")) (PList) (PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "paramEnv" ((PCons (PCon "PWild") (PVar "rest")) (PCons PWild (PVar "tys")) (PVar "i")) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EVar "tys")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "paramEnv" ((PCons (PCon "PWild") (PVar "rest")) (PList) (PVar "i")) (EApp (EApp (EApp (EVar "paramEnv") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "paramEnv" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "llvm: function parameters must be plain variables"))))
