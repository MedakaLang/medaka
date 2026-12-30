# META
source_lines=299
stages=DESUGAR,MARK
# SOURCE
-- The static type of a binder, a function and an expression, read from the stamps
-- Core carries.

import backend.emit_support.{isExactCall}
import backend.extern_catalog.{LlvmFamily(..), llvmFamily}
import backend.llvm_emit_ops.{isCmpOp}
import backend.llvm_emit_raw_exprs.{scalarTagIsFloat}
import backend.llvm_emit_shapes.{hasArgs}
import backend.llvm_emit_sigs.{fnRetTy}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{runtimeName}
import backend.llvm_emit_types.{
  fieldNameToLTy, LTy(..), FnSig(..), isLocal, runtimeLTy
}
import backend.trmc_analysis.{flattenApp, bindName, clauseArityOf}
import frontend.ast.{
  isWildPat, Lit(..), Pat(..), BinderId(..), RecPatField(..), isU64Head,
  isI64Head
}
import ir.core_ir.{
  CExpr(..), isRuntimeBoundHead, CBind(..), CClause(..), CStmt(..), CArm(..),
  CallMode, intNumTestName
}
import map as BM
import support.ordmap.{OrdMap, omInsert, omLookup, omEmpty}
import support.util.{contains}
import types.runtime_types.{BinderRow, RuntimeType(..), binderOrdinal}

-- Record closure word [w]'s result as LTFloat when the lambda's [body] is a Float
-- (`typeOf` over the enclosing locals and the lambda's own parameters), so a
-- saturated indirect call of it types its result LTFloat.
export
recordClosureResult : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Pat ->
  CExpr ->
  Unit
recordClosureResult e env w pats body =
  match typeOf e (bindPatsStamps e env pats) body
    LTFloat => e.closureRetTy := (w, LTFloat) :: !e.closureRetTy
    _ => ()

-- after a SATURATED known-fn call whose callee returns a float-returning closure,
-- record the result word as a float-returning closure (`e.closureRetTy`) so a later
-- indirect call of it types its result LTFloat.
export
recordFloatClosureResult : Emit -> String -> CallMode -> (String, LTy) -> Unit
recordFloatClosureResult e fname mode (reg, _) =
  if isExactCall mode && contains fname !e.floatClosureFns then
    e.closureRetTy := (reg, LTFloat) :: !e.closureRetTy

-- A parameter's static type is its binder's stamp and a function's result is its
-- return stamp (`DeclFacts.factBinders`).  `core_validate.validateBinderStamps`
-- refuses a program with an unstamped binder before emission starts
-- (`unprovidedExterns`), so nothing here is recovered from how a value is used.

-- The program's binder table, keyed by the ordinal of each row's id, which no
-- other binder in the process shares.
export
binderRowsOf : List BinderRow -> BM.Map Int BinderRow
binderRowsOf rows = BM.fromList (map (r => (binderOrdinal r.brId, r)) rows)

export
stampRow : Emit -> BinderId -> BinderRow
stampRow e (BinderId m n) = match BM.get n e.binderRows
  Some row => row
  None =>
    panic
      "llvm: binder \{m}#\{intToString n} has no stamped type (internal error)"

-- the runtime type binder [bid] holds
binderStamp : Emit -> BinderId -> RuntimeType
binderStamp e bid = (stampRow e bid).brType

-- the static type of what binder [bid] holds
export
binderLTy : Emit -> BinderId -> LTy
binderLTy e bid = runtimeLTy (binderStamp e bid)

-- the static type of what function binder [bid] returns
returnLTy : Emit -> BinderId -> LTy
returnLTy e bid = match (stampRow e bid).brReturns
  Some t => runtimeLTy t
  None =>
    panic
      "llvm: function binder #\{intToString (binderOrdinal bid)} has no return stamp (internal error)"

-- the static type of a value a literal pattern or expression states
litTy : Lit -> LTy
litTy (LInt _) = LTInt
litTy (LFloat _) = LTFloat
litTy (LBool _) = LTBool
litTy (LString _) = LTStr
litTy (LChar _) = LTChar
litTy (LByte _) = LTInt
litTy (LU64 _ _) = LTU64
litTy (LI64 _ _) = LTI64
litTy LUnit = LTInt

-- The static type of the value a parameter pattern matches: a variable's stamp,
-- the type a literal or range states, a constructor cell for any destructuring
-- pattern, and nothing stated for a wildcard.
export
patLTy : Emit -> Pat -> LTy
patLTy e (PVar _ _ bid) = binderLTy e bid
patLTy e (PAs _ _ bid _) = binderLTy e bid
patLTy _ (PLit l) = litTy l
patLTy _ (PRng l _ _) = litTy l
patLTy _ PWild = runtimeLTy RTValue
patLTy _ _ = LTCon

-- the runtime type a parameter variable is stamped with (RTValue for any other
-- pattern: a raw worker takes only plain variables)
export
patStamp : Emit -> Pat -> RuntimeType
patStamp e (PVar _ _ bid) = binderStamp e bid
patStamp _ _ = RTValue

-- Every top-level function's signature, from its stamps.
export
programSigs : Emit -> List CBind -> List (String, FnSig)
programSigs e binds = map (b => (bindName b, bindSig e b)) binds

-- A function's parameter types and its result type.  Parameter i is typed by the
-- first clause that binds a variable there, else by the first clause that does
-- not ignore it.
bindSig : Emit -> CBind -> FnSig
bindSig e (CBind _ clauses _ bid) =
  FnSig (clauseParamTys e clauses 0 (clauseArityOf clauses)) (returnLTy e bid)

clauseParamTys : Emit -> List CClause -> Int -> Int -> List LTy
clauseParamTys e clauses i0 n = go i0
  where
    go i
      | i >= n = []
      | otherwise = clausesParamTy e clauses i :: go (i + 1)

clausesParamTy : Emit -> List CClause -> Int -> LTy
clausesParamTy e clauses i = match firstPatAt isBinderPat clauses i
  Some p => patLTy e p
  None => match firstPatAt (p => not (isWildPat p)) clauses i
    Some p => patLTy e p
    None => runtimeLTy RTValue

firstPatAt : (Pat -> Bool) -> List CClause -> Int -> Option Pat
firstPatAt keep xs0 i = go xs0
  where
    go [] = None
    go ((CClause pats _) :: rest) = match nthPat pats i
      Some p => if keep p then Some p else go rest
      None => go rest

isBinderPat : Pat -> Bool
isBinderPat (PVar _ _ _) = True
isBinderPat (PAs _ _ _ _) = True
isBinderPat _ = False

export
nthPat : List Pat -> Int -> Option Pat
nthPat (p :: _) 0 = Some p
nthPat (_ :: rest) i = nthPat rest (i - 1)
nthPat [] _ = None

-- Each top-level value binding's stamped type (`main` included), by name.
export
globalStampTys : BM.Map Int BinderRow -> List CBind -> OrdMap LTy
globalStampTys rows binds =
  fold
    (acc b => match b
      CBind name _ _ (BinderId _ n) => match BM.get n rows
        Some row => omInsert name (runtimeLTy row.brType) acc
        None => acc)
    omEmpty
    binds

-- Every variable a pattern binds, at its stamped type, added to [env] (with no
-- operand: these environments are read only for types).
bindPatStamps : Emit -> OrdMap (String, LTy) -> Pat -> OrdMap (String, LTy)
bindPatStamps e env (PVar x _ bid) = omInsert x ("", binderLTy e bid) env
bindPatStamps e env (PAs x _ bid p) =
  bindPatStamps e (omInsert x ("", binderLTy e bid) env) p
bindPatStamps e env (PCon _ _ ps) = bindPatsStamps e env ps
bindPatStamps e env (PTuple ps) = bindPatsStamps e env ps
bindPatStamps e env (PList ps) = bindPatsStamps e env ps
bindPatStamps e env (PCons h t) = bindPatsStamps e env [h, t]
bindPatStamps e env (PRec _ _ fields _) =
  fold (acc f => bindFieldStamps e acc f) env fields
bindPatStamps _ env (PWild | PLit _ | POr _ | PRng _ _ _ | PAnn _ _ | PLoc _ _) =
  env

export
bindPatsStamps : Emit ->
  OrdMap (String, LTy) ->
  List Pat ->
  OrdMap (String, LTy)
bindPatsStamps e env pats = fold (acc p => bindPatStamps e acc p) env pats

bindFieldStamps : Emit ->
  OrdMap (String, LTy) ->
  RecPatField ->
  OrdMap (String, LTy)
bindFieldStamps e env (RecPatField x _ bid None) =
  omInsert x ("", binderLTy e bid) env
bindFieldStamps e env (RecPatField _ _ _ (Some p)) = bindPatStamps e env p

-- The static type of an expression, read structurally off stamped Core without
-- emitting it: a literal states its own type, a variable its binder's stamp (in
-- [env], else a top-level value's), an operator node its stamped scalar tag, and a
-- call its callee's return stamp.  For the sites that need a type without
-- emitting the expression: a lifted closure's result, a file-bound thunk's.
export
typeOf : Emit -> OrdMap (String, LTy) -> CExpr -> LTy
typeOf _ _ (CLit l) = litTy l
-- a list literal / range-list is a chain of Cons/Nil cells
typeOf _ _ (CList _) = LTCon
typeOf e env (CStatic x) = typeOf e env x
typeOf _ _ (CRangeList _ _ _) = LTCon
typeOf e env (CVar x _) = match omLookup x env
  Some (_, t) => valueLTy t
  None => globalStampTy e x
typeOf e env (CBinPrim op l _ tag _)
  | isCmpOp op = LTBool
  | op == "::" = LTCon
  | isU64Head tag = LTU64
  | isI64Head tag = LTI64
  | scalarTagIsFloat tag = LTFloat
  | otherwise = typeOf e env l
typeOf e env (CUnOp "-" x tag _) =
  optionOrElse (_ => typeOf e env x) (fieldNameToLTy tag)
typeOf e env (CIf _ t _) = typeOf e env t
typeOf e env (CLet _ pat _ body) = typeOf e (bindPatStamps e env pat) body
typeOf e env (CLetGroup binds body) =
  typeOf e (fold (acc b => bindGroupStamp e acc b) env binds) body
typeOf e env (CBlock stmts) = blockTy e env stmts
-- a decision's arms agree on their type (well-typed match)
typeOf e env (CDecision _ arms _) = match arms
  (CArm pat _ body) :: _ => typeOf e (bindPatStamps e env pat) body
  _ => runtimeLTy RTValue
-- A constrained-function or method occurrence (CDict/CMethod) carries the SAME
-- callee name as the bare CVar would; its emit path (`emitDictApp`/`emitMethod`)
-- types the result via `fnRetTy e name`, so this twin reads the same stamp.
typeOf e env app =
  let (hd, args) = flattenApp app []
  match hd
    CVar fname _ =>
      if isRuntimeBoundHead fname then match args
        [_, CLam _ body] => typeOf e env body
        _ => runtimeLTy RTValue
      else if fname == intNumTestName then
        LTBool
      else if isLocal env fname then
        runtimeLTy RTValue
      else if hasArgs args then
        callRetTy e fname
      else
        typeOf e env hd
    CDict fname _ =>
      if isLocal env fname then runtimeLTy RTValue else callRetTy e fname
    CMethod fname _ => callRetTy e fname
    _ => runtimeLTy RTValue

-- a top-level value's type from its typecheck stamp, a bare word when unstamped
globalStampTy : Emit -> String -> LTy
globalStampTy e x =
  optionOrElse (_ => runtimeLTy RTValue) (omLookup x e.globalTys)

-- the type a local's recorded LTy reads as, its raw register kinds as the word
valueLTy : LTy -> LTy
valueLTy LTFloatU = LTFloat
valueLTy LTFloatS = LTFloat
valueLTy LTU64U = LTU64
valueLTy LTU32U = LTInt
valueLTy LTI32U = LTInt
valueLTy t = t

-- a let-group member's own stamp: a value's type, a function's closure
bindGroupStamp : Emit -> OrdMap (String, LTy) -> CBind -> OrdMap (String, LTy)
bindGroupStamp e env (CBind name _ _ bid) =
  omInsert name ("", binderLTy e bid) env

-- The return type of a known function, from its return stamp.  IO output externs
-- (putStr/putStrLn/…) and abort externs (exit/panic/…) are not functions of the
-- program and resolve to LTUnit up front, matching the real emit paths
-- (`emitPlannedNative`, `emitAbortExtern`).
callRetTy : Emit -> String -> LTy
callRetTy e fname = match llvmFamily (runtimeName e fname)
  Some LlvmIo => LTUnit
  Some LlvmAbort => LTUnit
  _ => fnRetTy e fname

-- a block's value is its last statement's; a trailing `let` yields Unit
blockTy : Emit -> OrdMap (String, LTy) -> List CStmt -> LTy
blockTy e env [CSExpr ex] = typeOf e env ex
blockTy e env ((CSExpr _) :: rest) = blockTy e env rest
blockTy e env ((CSLet _ pat _) :: rest) =
  blockTy e (bindPatStamps e env pat) rest
blockTy e env ((CSAssign _ _) :: rest) = blockTy e env rest
blockTy _ _ _ = LTUnit
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "isExactCall" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "LlvmFamily" true) (mem "llvmFamily" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isCmpOp" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_exprs") ((mem "scalarTagIsFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "hasArgs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "fnRetTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "fieldNameToLTy" false) (mem "LTy" true) (mem "FnSig" true) (mem "isLocal" false) (mem "runtimeLTy" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false) (mem "bindName" false) (mem "clauseArityOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "Lit" true) (mem "Pat" true) (mem "BinderId" true) (mem "RecPatField" true) (mem "isU64Head" false) (mem "isI64Head" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "isRuntimeBoundHead" false) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true) (mem "CArm" true) (mem "CallMode" false) (mem "intNumTestName" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "RuntimeType" true) (mem "binderOrdinal" false))))
(DTypeSig true "recordClosureResult" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "recordClosureResult" ((PVar "e") (PVar "env") (PVar "w") (PVar "pats") (PVar "body")) (EMatch (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "pats"))) (EVar "body")) (arm (PCon "LTFloat") () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EBinOp "::" (ETuple (EVar "w") (EVar "LTFloat")) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy"))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "recordFloatClosureResult" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CallMode") (TyFun (TyTuple (TyCon "String") (TyCon "LTy")) (TyCon "Unit"))))))
(DFunDef false "recordFloatClosureResult" ((PVar "e") (PVar "fname") (PVar "mode") (PTuple (PVar "reg") PWild)) (EIf (EBinOp "&&" (EApp (EVar "isExactCall") (EVar "mode")) (EApp (EApp (EVar "contains") (EVar "fname")) (EUnOp "!" (EFieldAccess (EVar "e") "floatClosureFns")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EBinOp "::" (ETuple (EVar "reg") (EVar "LTFloat")) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy")))) (ELit LUnit)))
(DTypeSig true "binderRowsOf" (TyFun (TyApp (TyCon "List") (TyCon "BinderRow")) (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))))
(DFunDef false "binderRowsOf" ((PVar "rows")) (EApp (EVar "BM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "r") "brId")) (EVar "r")))) (EVar "rows"))))
(DTypeSig true "stampRow" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "BinderRow"))))
(DFunDef false "stampRow" ((PVar "e") (PCon "BinderId" (PVar "m") (PVar "n"))) (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EFieldAccess (EVar "e") "binderRows")) (arm (PCon "Some" (PVar "row")) () (EVar "row")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: binder ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " has no stamped type (internal error)")))))))
(DTypeSig false "binderStamp" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "RuntimeType"))))
(DFunDef false "binderStamp" ((PVar "e") (PVar "bid")) (EFieldAccess (EApp (EApp (EVar "stampRow") (EVar "e")) (EVar "bid")) "brType"))
(DTypeSig true "binderLTy" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "LTy"))))
(DFunDef false "binderLTy" ((PVar "e") (PVar "bid")) (EApp (EVar "runtimeLTy") (EApp (EApp (EVar "binderStamp") (EVar "e")) (EVar "bid"))))
(DTypeSig false "returnLTy" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "LTy"))))
(DFunDef false "returnLTy" ((PVar "e") (PVar "bid")) (EMatch (EFieldAccess (EApp (EApp (EVar "stampRow") (EVar "e")) (EVar "bid")) "brReturns") (arm (PCon "Some" (PVar "t")) () (EApp (EVar "runtimeLTy") (EVar "t"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: function binder #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid"))))) (ELit (LString " has no return stamp (internal error)")))))))
(DTypeSig false "litTy" (TyFun (TyCon "Lit") (TyCon "LTy")))
(DFunDef false "litTy" ((PCon "LInt" PWild)) (EVar "LTInt"))
(DFunDef false "litTy" ((PCon "LFloat" PWild)) (EVar "LTFloat"))
(DFunDef false "litTy" ((PCon "LBool" PWild)) (EVar "LTBool"))
(DFunDef false "litTy" ((PCon "LString" PWild)) (EVar "LTStr"))
(DFunDef false "litTy" ((PCon "LChar" PWild)) (EVar "LTChar"))
(DFunDef false "litTy" ((PCon "LByte" PWild)) (EVar "LTInt"))
(DFunDef false "litTy" ((PCon "LU64" PWild PWild)) (EVar "LTU64"))
(DFunDef false "litTy" ((PCon "LI64" PWild PWild)) (EVar "LTI64"))
(DFunDef false "litTy" ((PCon "LUnit")) (EVar "LTInt"))
(DTypeSig true "patLTy" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyCon "LTy"))))
(DFunDef false "patLTy" ((PVar "e") (PCon "PVar" PWild PWild (PVar "bid"))) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))
(DFunDef false "patLTy" ((PVar "e") (PCon "PAs" PWild PWild (PVar "bid") PWild)) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))
(DFunDef false "patLTy" (PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "litTy") (EVar "l")))
(DFunDef false "patLTy" (PWild (PCon "PRng" (PVar "l") PWild PWild)) (EApp (EVar "litTy") (EVar "l")))
(DFunDef false "patLTy" (PWild (PCon "PWild")) (EApp (EVar "runtimeLTy") (EVar "RTValue")))
(DFunDef false "patLTy" (PWild PWild) (EVar "LTCon"))
(DTypeSig true "patStamp" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyCon "RuntimeType"))))
(DFunDef false "patStamp" ((PVar "e") (PCon "PVar" PWild PWild (PVar "bid"))) (EApp (EApp (EVar "binderStamp") (EVar "e")) (EVar "bid")))
(DFunDef false "patStamp" (PWild PWild) (EVar "RTValue"))
(DTypeSig true "programSigs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FnSig"))))))
(DFunDef false "programSigs" ((PVar "e") (PVar "binds")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EApp (EVar "bindSig") (EVar "e")) (EVar "b"))))) (EVar "binds")))
(DTypeSig false "bindSig" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyCon "FnSig"))))
(DFunDef false "bindSig" ((PVar "e") (PCon "CBind" PWild (PVar "clauses") PWild (PVar "bid"))) (EApp (EApp (EVar "FnSig") (EApp (EApp (EApp (EApp (EVar "clauseParamTys") (EVar "e")) (EVar "clauses")) (ELit (LInt 0))) (EApp (EVar "clauseArityOf") (EVar "clauses")))) (EApp (EApp (EVar "returnLTy") (EVar "e")) (EVar "bid"))))
(DTypeSig false "clauseParamTys" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LTy")))))))
(DFunDef false "clauseParamTys" ((PVar "e") (PVar "clauses") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "clausesParamTy") (EVar "e")) (EVar "clauses")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "clausesParamTy" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "LTy")))))
(DFunDef false "clausesParamTy" ((PVar "e") (PVar "clauses") (PVar "i")) (EMatch (EApp (EApp (EApp (EVar "firstPatAt") (EVar "isBinderPat")) (EVar "clauses")) (EVar "i")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patLTy") (EVar "e")) (EVar "p"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "firstPatAt") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isWildPat") (EVar "p"))))) (EVar "clauses")) (EVar "i")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patLTy") (EVar "e")) (EVar "p"))) (arm (PCon "None") () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))))
(DTypeSig false "firstPatAt" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Pat"))))))
(DFunDef false "firstPatAt" ((PVar "keep") (PVar "xs0") (PVar "i")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PVar "p")) () (EIf (EApp (EVar "keep") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "isBinderPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBinderPat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBinderPat" ((PCon "PAs" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBinderPat" (PWild) (EVar "False"))
(DTypeSig true "nthPat" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "nthPat" ((PCons (PVar "p") PWild) (PLit (LInt 0))) (EApp (EVar "Some") (EVar "p")))
(DFunDef false "nthPat" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "nthPat") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "nthPat" ((PList) PWild) (EVar "None"))
(DTypeSig true "globalStampTys" (TyFun (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "LTy")))))
(DFunDef false "globalStampTys" ((PVar "rows") (PVar "binds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") PWild PWild (PCon "BinderId" PWild (PVar "n"))) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "runtimeLTy") (EFieldAccess (EVar "row") "brType"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "binds")))
(DTypeSig false "bindPatStamps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env"))) (EVar "p")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "ps")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "ps")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "ps")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EListLit (EVar "h") (EVar "t"))))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "f")) (EApp (EApp (EApp (EVar "bindFieldStamps") (EVar "e")) (EVar "acc")) (EVar "f")))) (EVar "env")) (EVar "fields")))
(DFunDef false "bindPatStamps" (PWild (PVar "env") (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "env"))
(DTypeSig true "bindPatsStamps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindPatsStamps" ((PVar "e") (PVar "env") (PVar "pats")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "acc")) (EVar "p")))) (EVar "env")) (EVar "pats")))
(DTypeSig false "bindFieldStamps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RecPatField") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindFieldStamps" ((PVar "e") (PVar "env") (PCon "RecPatField" (PVar "x") PWild (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DFunDef false "bindFieldStamps" ((PVar "e") (PVar "env") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "p")))
(DTypeSig true "typeOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "LTy")))))
(DFunDef false "typeOf" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litTy") (EVar "l")))
(DFunDef false "typeOf" (PWild PWild (PCon "CList" PWild)) (EVar "LTCon"))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CStatic" (PVar "x"))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "x")))
(DFunDef false "typeOf" (PWild PWild (PCon "CRangeList" PWild PWild PWild)) (EVar "LTCon"))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PVar "t"))) () (EApp (EVar "valueLTy") (EVar "t"))) (arm (PCon "None") () (EApp (EApp (EVar "globalStampTy") (EVar "e")) (EVar "x")))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") PWild (PVar "tag") PWild)) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EVar "LTBool") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "LTCon") (EIf (EApp (EVar "isU64Head") (EVar "tag")) (EVar "LTU64") (EIf (EApp (EVar "isI64Head") (EVar "tag")) (EVar "LTI64") (EIf (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (EVar "LTFloat") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "x")))) (EApp (EVar "fieldNameToLTy") (EVar "tag"))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CIf" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "t")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CLet" PWild (PVar "pat") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "pat"))) (EVar "body")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "bindGroupStamp") (EVar "e")) (EVar "acc")) (EVar "b")))) (EVar "env")) (EVar "binds"))) (EVar "body")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EVar "env")) (EVar "stmts")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EMatch (EVar "arms") (arm (PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) PWild) () (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "pat"))) (EVar "body"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "fname") PWild) () (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "fname")) (EMatch (EVar "args") (arm (PList PWild (PCon "CLam" PWild (PVar "body"))) () (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "body"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue")))) (EIf (EBinOp "==" (EVar "fname") (EVar "intNumTestName")) (EVar "LTBool") (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname")) (EApp (EVar "runtimeLTy") (EVar "RTValue")) (EIf (EApp (EVar "hasArgs") (EVar "args")) (EApp (EApp (EVar "callRetTy") (EVar "e")) (EVar "fname")) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "hd"))))))) (arm (PCon "CDict" (PVar "fname") PWild) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname")) (EApp (EVar "runtimeLTy") (EVar "RTValue")) (EApp (EApp (EVar "callRetTy") (EVar "e")) (EVar "fname")))) (arm (PCon "CMethod" (PVar "fname") PWild) () (EApp (EApp (EVar "callRetTy") (EVar "e")) (EVar "fname"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))))
(DTypeSig false "globalStampTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "globalStampTy" ((PVar "e") (PVar "x")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "runtimeLTy") (EVar "RTValue")))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "e") "globalTys"))))
(DTypeSig false "valueLTy" (TyFun (TyCon "LTy") (TyCon "LTy")))
(DFunDef false "valueLTy" ((PCon "LTFloatU")) (EVar "LTFloat"))
(DFunDef false "valueLTy" ((PCon "LTFloatS")) (EVar "LTFloat"))
(DFunDef false "valueLTy" ((PCon "LTU64U")) (EVar "LTU64"))
(DFunDef false "valueLTy" ((PCon "LTU32U")) (EVar "LTInt"))
(DFunDef false "valueLTy" ((PCon "LTI32U")) (EVar "LTInt"))
(DFunDef false "valueLTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "bindGroupStamp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindGroupStamp" ((PVar "e") (PVar "env") (PCon "CBind" (PVar "name") PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DTypeSig false "callRetTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "callRetTy" ((PVar "e") (PVar "fname")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "fname"))) (arm (PCon "Some" (PCon "LlvmIo")) () (EVar "LTUnit")) (arm (PCon "Some" (PCon "LlvmAbort")) () (EVar "LTUnit")) (arm PWild () (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "fname")))))
(DTypeSig false "blockTy" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "LTy")))))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PCons (PCon "CSExpr" PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EVar "env")) (EVar "rest")))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "pat"))) (EVar "rest")))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PCons (PCon "CSAssign" PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EVar "env")) (EVar "rest")))
(DFunDef false "blockTy" (PWild PWild PWild) (EVar "LTUnit"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "isExactCall" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "LlvmFamily" true) (mem "llvmFamily" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isCmpOp" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_exprs") ((mem "scalarTagIsFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "hasArgs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "fnRetTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "fieldNameToLTy" false) (mem "LTy" true) (mem "FnSig" true) (mem "isLocal" false) (mem "runtimeLTy" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false) (mem "bindName" false) (mem "clauseArityOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "Lit" true) (mem "Pat" true) (mem "BinderId" true) (mem "RecPatField" true) (mem "isU64Head" false) (mem "isI64Head" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "isRuntimeBoundHead" false) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true) (mem "CArm" true) (mem "CallMode" false) (mem "intNumTestName" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "RuntimeType" true) (mem "binderOrdinal" false))))
(DTypeSig true "recordClosureResult" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "recordClosureResult" ((PVar "e") (PVar "env") (PVar "w") (PVar "pats") (PVar "body")) (EMatch (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "pats"))) (EVar "body")) (arm (PCon "LTFloat") () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EBinOp "::" (ETuple (EVar "w") (EVar "LTFloat")) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy"))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "recordFloatClosureResult" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CallMode") (TyFun (TyTuple (TyCon "String") (TyCon "LTy")) (TyCon "Unit"))))))
(DFunDef false "recordFloatClosureResult" ((PVar "e") (PVar "fname") (PVar "mode") (PTuple (PVar "reg") PWild)) (EIf (EBinOp "&&" (EApp (EVar "isExactCall") (EVar "mode")) (EApp (EApp (EVar "contains") (EVar "fname")) (EUnOp "!" (EFieldAccess (EVar "e") "floatClosureFns")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EBinOp "::" (ETuple (EVar "reg") (EVar "LTFloat")) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy")))) (ELit LUnit)))
(DTypeSig true "binderRowsOf" (TyFun (TyApp (TyCon "List") (TyCon "BinderRow")) (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))))
(DFunDef false "binderRowsOf" ((PVar "rows")) (EApp (EVar "BM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "r") "brId")) (EVar "r")))) (EVar "rows"))))
(DTypeSig true "stampRow" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "BinderRow"))))
(DFunDef false "stampRow" ((PVar "e") (PCon "BinderId" (PVar "m") (PVar "n"))) (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EFieldAccess (EVar "e") "binderRows")) (arm (PCon "Some" (PVar "row")) () (EVar "row")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: binder ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " has no stamped type (internal error)")))))))
(DTypeSig false "binderStamp" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "RuntimeType"))))
(DFunDef false "binderStamp" ((PVar "e") (PVar "bid")) (EFieldAccess (EApp (EApp (EVar "stampRow") (EVar "e")) (EVar "bid")) "brType"))
(DTypeSig true "binderLTy" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "LTy"))))
(DFunDef false "binderLTy" ((PVar "e") (PVar "bid")) (EApp (EVar "runtimeLTy") (EApp (EApp (EVar "binderStamp") (EVar "e")) (EVar "bid"))))
(DTypeSig false "returnLTy" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "LTy"))))
(DFunDef false "returnLTy" ((PVar "e") (PVar "bid")) (EMatch (EFieldAccess (EApp (EApp (EVar "stampRow") (EVar "e")) (EVar "bid")) "brReturns") (arm (PCon "Some" (PVar "t")) () (EApp (EVar "runtimeLTy") (EVar "t"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: function binder #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid"))))) (ELit (LString " has no return stamp (internal error)")))))))
(DTypeSig false "litTy" (TyFun (TyCon "Lit") (TyCon "LTy")))
(DFunDef false "litTy" ((PCon "LInt" PWild)) (EVar "LTInt"))
(DFunDef false "litTy" ((PCon "LFloat" PWild)) (EVar "LTFloat"))
(DFunDef false "litTy" ((PCon "LBool" PWild)) (EVar "LTBool"))
(DFunDef false "litTy" ((PCon "LString" PWild)) (EVar "LTStr"))
(DFunDef false "litTy" ((PCon "LChar" PWild)) (EVar "LTChar"))
(DFunDef false "litTy" ((PCon "LByte" PWild)) (EVar "LTInt"))
(DFunDef false "litTy" ((PCon "LU64" PWild PWild)) (EVar "LTU64"))
(DFunDef false "litTy" ((PCon "LI64" PWild PWild)) (EVar "LTI64"))
(DFunDef false "litTy" ((PCon "LUnit")) (EVar "LTInt"))
(DTypeSig true "patLTy" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyCon "LTy"))))
(DFunDef false "patLTy" ((PVar "e") (PCon "PVar" PWild PWild (PVar "bid"))) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))
(DFunDef false "patLTy" ((PVar "e") (PCon "PAs" PWild PWild (PVar "bid") PWild)) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))
(DFunDef false "patLTy" (PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "litTy") (EVar "l")))
(DFunDef false "patLTy" (PWild (PCon "PRng" (PVar "l") PWild PWild)) (EApp (EVar "litTy") (EVar "l")))
(DFunDef false "patLTy" (PWild (PCon "PWild")) (EApp (EVar "runtimeLTy") (EVar "RTValue")))
(DFunDef false "patLTy" (PWild PWild) (EVar "LTCon"))
(DTypeSig true "patStamp" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyCon "RuntimeType"))))
(DFunDef false "patStamp" ((PVar "e") (PCon "PVar" PWild PWild (PVar "bid"))) (EApp (EApp (EVar "binderStamp") (EVar "e")) (EVar "bid")))
(DFunDef false "patStamp" (PWild PWild) (EVar "RTValue"))
(DTypeSig true "programSigs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FnSig"))))))
(DFunDef false "programSigs" ((PVar "e") (PVar "binds")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EApp (EVar "bindSig") (EVar "e")) (EVar "b"))))) (EVar "binds")))
(DTypeSig false "bindSig" (TyFun (TyCon "Emit") (TyFun (TyCon "CBind") (TyCon "FnSig"))))
(DFunDef false "bindSig" ((PVar "e") (PCon "CBind" PWild (PVar "clauses") PWild (PVar "bid"))) (EApp (EApp (EVar "FnSig") (EApp (EApp (EApp (EApp (EVar "clauseParamTys") (EVar "e")) (EVar "clauses")) (ELit (LInt 0))) (EApp (EVar "clauseArityOf") (EVar "clauses")))) (EApp (EApp (EVar "returnLTy") (EVar "e")) (EVar "bid"))))
(DTypeSig false "clauseParamTys" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LTy")))))))
(DFunDef false "clauseParamTys" ((PVar "e") (PVar "clauses") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "clausesParamTy") (EVar "e")) (EVar "clauses")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "clausesParamTy" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "LTy")))))
(DFunDef false "clausesParamTy" ((PVar "e") (PVar "clauses") (PVar "i")) (EMatch (EApp (EApp (EApp (EVar "firstPatAt") (EVar "isBinderPat")) (EVar "clauses")) (EVar "i")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patLTy") (EVar "e")) (EVar "p"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "firstPatAt") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isWildPat") (EVar "p"))))) (EVar "clauses")) (EVar "i")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patLTy") (EVar "e")) (EVar "p"))) (arm (PCon "None") () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))))
(DTypeSig false "firstPatAt" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Pat"))))))
(DFunDef false "firstPatAt" ((PVar "keep") (PVar "xs0") (PVar "i")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "nthPat") (EVar "pats")) (EVar "i")) (arm (PCon "Some" (PVar "p")) () (EIf (EApp (EVar "keep") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "isBinderPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBinderPat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBinderPat" ((PCon "PAs" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBinderPat" (PWild) (EVar "False"))
(DTypeSig true "nthPat" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "nthPat" ((PCons (PVar "p") PWild) (PLit (LInt 0))) (EApp (EVar "Some") (EVar "p")))
(DFunDef false "nthPat" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "nthPat") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "nthPat" ((PList) PWild) (EVar "None"))
(DTypeSig true "globalStampTys" (TyFun (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "LTy")))))
(DFunDef false "globalStampTys" ((PVar "rows") (PVar "binds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") PWild PWild (PCon "BinderId" PWild (PVar "n"))) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "runtimeLTy") (EFieldAccess (EVar "row") "brType"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "binds")))
(DTypeSig false "bindPatStamps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env"))) (EVar "p")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "ps")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "ps")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EVar "ps")))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "bindPatsStamps") (EVar "e")) (EVar "env")) (EListLit (EVar "h") (EVar "t"))))
(DFunDef false "bindPatStamps" ((PVar "e") (PVar "env") (PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "f")) (EApp (EApp (EApp (EVar "bindFieldStamps") (EVar "e")) (EVar "acc")) (EVar "f")))) (EVar "env")) (EVar "fields")))
(DFunDef false "bindPatStamps" (PWild (PVar "env") (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "env"))
(DTypeSig true "bindPatsStamps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindPatsStamps" ((PVar "e") (PVar "env") (PVar "pats")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "acc")) (EVar "p")))) (EVar "env")) (EVar "pats")))
(DTypeSig false "bindFieldStamps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RecPatField") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindFieldStamps" ((PVar "e") (PVar "env") (PCon "RecPatField" (PVar "x") PWild (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DFunDef false "bindFieldStamps" ((PVar "e") (PVar "env") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "p")))
(DTypeSig true "typeOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "LTy")))))
(DFunDef false "typeOf" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litTy") (EVar "l")))
(DFunDef false "typeOf" (PWild PWild (PCon "CList" PWild)) (EVar "LTCon"))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CStatic" (PVar "x"))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "x")))
(DFunDef false "typeOf" (PWild PWild (PCon "CRangeList" PWild PWild PWild)) (EVar "LTCon"))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PVar "t"))) () (EApp (EVar "valueLTy") (EVar "t"))) (arm (PCon "None") () (EApp (EApp (EVar "globalStampTy") (EVar "e")) (EVar "x")))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") PWild (PVar "tag") PWild)) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EVar "LTBool") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "LTCon") (EIf (EApp (EVar "isU64Head") (EVar "tag")) (EVar "LTU64") (EIf (EApp (EVar "isI64Head") (EVar "tag")) (EVar "LTI64") (EIf (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (EVar "LTFloat") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "x")))) (EApp (EVar "fieldNameToLTy") (EVar "tag"))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CIf" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "t")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CLet" PWild (PVar "pat") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "pat"))) (EVar "body")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "bindGroupStamp") (EVar "e")) (EVar "acc")) (EVar "b")))) (EVar "env")) (EVar "binds"))) (EVar "body")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EVar "env")) (EVar "stmts")))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EMatch (EVar "arms") (arm (PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) PWild) () (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "pat"))) (EVar "body"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))
(DFunDef false "typeOf" ((PVar "e") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "fname") PWild) () (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "fname")) (EMatch (EVar "args") (arm (PList PWild (PCon "CLam" PWild (PVar "body"))) () (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "body"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue")))) (EIf (EBinOp "==" (EVar "fname") (EVar "intNumTestName")) (EVar "LTBool") (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname")) (EApp (EVar "runtimeLTy") (EVar "RTValue")) (EIf (EApp (EVar "hasArgs") (EVar "args")) (EApp (EApp (EVar "callRetTy") (EVar "e")) (EVar "fname")) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "hd"))))))) (arm (PCon "CDict" (PVar "fname") PWild) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname")) (EApp (EVar "runtimeLTy") (EVar "RTValue")) (EApp (EApp (EVar "callRetTy") (EVar "e")) (EVar "fname")))) (arm (PCon "CMethod" (PVar "fname") PWild) () (EApp (EApp (EVar "callRetTy") (EVar "e")) (EVar "fname"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))))
(DTypeSig false "globalStampTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "globalStampTy" ((PVar "e") (PVar "x")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "runtimeLTy") (EVar "RTValue")))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "e") "globalTys"))))
(DTypeSig false "valueLTy" (TyFun (TyCon "LTy") (TyCon "LTy")))
(DFunDef false "valueLTy" ((PCon "LTFloatU")) (EVar "LTFloat"))
(DFunDef false "valueLTy" ((PCon "LTFloatS")) (EVar "LTFloat"))
(DFunDef false "valueLTy" ((PCon "LTU64U")) (EVar "LTU64"))
(DFunDef false "valueLTy" ((PCon "LTU32U")) (EVar "LTInt"))
(DFunDef false "valueLTy" ((PCon "LTI32U")) (EVar "LTInt"))
(DFunDef false "valueLTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "bindGroupStamp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "bindGroupStamp" ((PVar "e") (PVar "env") (PCon "CBind" (PVar "name") PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (ELit (LString "")) (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DTypeSig false "callRetTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "callRetTy" ((PVar "e") (PVar "fname")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "fname"))) (arm (PCon "Some" (PCon "LlvmIo")) () (EVar "LTUnit")) (arm (PCon "Some" (PCon "LlvmAbort")) () (EVar "LTUnit")) (arm PWild () (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "fname")))))
(DTypeSig false "blockTy" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "LTy")))))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PCons (PCon "CSExpr" PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EVar "env")) (EVar "rest")))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EApp (EApp (EApp (EVar "bindPatStamps") (EVar "e")) (EVar "env")) (EVar "pat"))) (EVar "rest")))
(DFunDef false "blockTy" ((PVar "e") (PVar "env") (PCons (PCon "CSAssign" PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTy") (EVar "e")) (EVar "env")) (EVar "rest")))
(DFunDef false "blockTy" (PWild PWild PWild) (EVar "LTUnit"))
