# META
source_lines=434
stages=DESUGAR,MARK
# SOURCE
-- Which expressions can be computed raw, as an unboxed double, `i64` or `i32`,
-- and which uses of a local need its word.

import backend.emit_support.{appParts}
import backend.llvm_emit_ctors.{ctorFieldTypeNamesOf}
import backend.llvm_emit_externs.{isAnyExtern}
import backend.llvm_emit_ops.{isArithOp, isCmpOp}
import backend.llvm_emit_shapes.{nthStr}
import backend.llvm_emit_sigs.{
  rawWorkerRet, rawWorkerCall, rawWorkerReturning, rawWorkerReturning32
}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{runtimeName}
import backend.llvm_emit_types.{
  fieldNameToLTy, LTy(..), isLocal, RawKind(..), RawWorker(..), rawKindOfHead,
  sameRawKind
}
import backend.native_call_plan.{
  NativeArgument(..), NativeResult(..), NativeCall, emitterCall
}
import backend.trmc_analysis.{flattenApp, lengthS, freeVars, lastStmtExpr}
import frontend.ast.{
  Lit(..), Pat(..), BinderId(..), isU64Head, isI32Head, isBoxed64Head,
  isTaggedFixedHead
}
import ir.core_ir.{CExpr(..), CStmt(..), CArm(..)}
import ir.core_walk.{guardBinders, patBinders}
import map as BM
import support.ordmap.{OrdMap, omInsert, omLookup}
import support.util.{listLen, contains, filterList}
import types.runtime_types.{RuntimeType(..)}

-- Is `ex` statically a `U64` that `emitU64Raw` computes on payloads?  Conservative:
-- a U64 literal, a local already holding a payload or cell, U64-stamped
-- arithmetic, a U64-valued `if`, a saturated kernel or kernel wrapper returning a
-- U64, and a saturated call of a worker with a raw result.  A false negative only
-- keeps the boxed path.
export
staticIsU64 : Emit -> OrdMap (String, LTy) -> CExpr -> Bool
staticIsU64 e env ex0 = go ex0
  where
    go (CLit (LU64 _ _)) = True
    go (CVar x _) = match omLookup x env
      Some (_, LTU64U) => True
      Some (_, LTU64) => True
      _ => False
    go (CBinPrim op _ _ tag _) = isU64Head tag && isArithOp op
    go (CIf _ t f) = go t && go f
    go ex = match flattenApp ex []
      (CVar f _, args) =>
        if isLocal env f then
          False
        else if isU64RawKernel (runtimeName e f) (lengthS args) then
          True
        else
          isSome (rawWorkerReturning e f (lengthS args) RawU64)
      _ => False

-- the heads computed as `i32`s.
export
isW32Head : String -> Bool
isW32Head tag = tag == "U32" || isI32Head tag

-- the kernels that keep an Int's low 32 bits: the same `trunc` for both.
export
isTruncate32 : String -> Bool
isTruncate32 f = f == "u32Truncate" || f == "i32Truncate"

-- whether a binder's stamp leaves room for a Float.
export
mayBeFloat : Emit -> BinderId -> Bool
mayBeFloat e (BinderId _ n) = match BM.get n e.binderRows
  Some row => row.brType == RTFloat || row.brType == RTValue
  None => True

export
isFloatLit : CExpr -> Bool
isFloatLit (CLit (LFloat _)) = True
isFloatLit _ = False

-- How far a `let`'s scope is searched for word reads: a bound, since a body of
-- many `let`s searches from each of them.
export
floatLetBudget : Int
floatLetBudget = 400

-- Is `ex` statically a U32 or an I32 that `emitU32Raw` computes on `i32`s, and
-- which?  Arithmetic stamped with either head, a local holding an `i32`, an `if`
-- whose arms agree, `u32Truncate`/`i32Truncate`, and a call of a worker with an
-- `i32` result.  RawWord when it is neither.
export
static32Kind : Emit -> OrdMap (String, LTy) -> CExpr -> RawKind
static32Kind e env ex0 = go ex0
  where
    go (CVar x _) = match omLookup x env
      Some (_, LTU32U) => RawU32
      Some (_, LTI32U) => RawI32
      _ => RawWord
    go (CBinPrim op _ _ tag _) =
      if isArithOp op then rawKindOfHead32 tag else RawWord
    go (CIf _ t f) =
      let k = go t
      if sameRawKind k (go f) then k else RawWord
    go ex = match flattenApp ex []
      (CVar f _, args) =>
        if isLocal env f then
          RawWord
        else if isTruncate32 (runtimeName e f) then
          if lengthS args == 1 then
            if runtimeName e f == "i32Truncate" then RawI32 else RawU32
          else
            RawWord
        else match rawWorkerReturning32 e f (lengthS args)
          Some (_, w) => rawWorkerRet w
          None => RawWord
      _ => RawWord

-- the `i32` kind of a head: RawWord unless it is `U32` or `I32`.
rawKindOfHead32 : String -> RawKind
rawKindOfHead32 tag = if isW32Head tag then rawKindOfHead tag else RawWord

-- How many occurrences of `x` in `ex` would read a raw U64 held in `x` as a
-- word, which boxes it: every occurrence `emitU64Raw` would not read as a
-- payload.  `raw` says whether `ex` itself is computed as a payload.  It
-- over-counts where it cannot tell (a match, a lambda, a constructor), which
-- only keeps a value boxed.  A worker parameter is held raw only at zero
-- (`rawWorkerOf`), a `let` at one or fewer (`bindLetRaw`).
export
u64Escapes : Emit -> String -> Bool -> CExpr -> Int
u64Escapes e x raw0 ex0 = go raw0 ex0
  where
    go raw (CVar y _) = if y == x && not raw then 1 else 0
    go _ (CLit _) = 0
    go _ (CBinPrim op l r tag _) =
      let inner = isBoxed64Head tag && (isArithOp op || isCmpOp op)
      go inner l + go inner r
    go raw (CIf c t f) = go False c + go raw t + go raw f
    go raw (CLet False (PVar y a bid) e1 e2) = match e1
      CLam _ _ => occurrencesOf x (CLet False (PVar y a bid) e1 e2)
      _ => go (u64Shaped e e1) e1 + (if y == x then 0 else go raw e2)
    go raw (CLet False pat e1 e2) =
      go False e1 + (if contains x (patBinders pat) then 0 else go raw e2)
    go raw (CBlock stmts) = u64EscapesBlock e x raw stmts
    -- a container literal or an access binds nothing, so its parts are read as
    -- words (`U64.toIntTruncating x` inside one reads `x` as a payload).
    go _ (CArray es) = u64EscapesWords e x es
    go _ (CTuple es) = u64EscapesWords e x es
    go _ (CList es) = u64EscapesWords e x es
    go _ (CUnOp _ a _ _) = go False a
    go _raw ex = match flattenApp ex []
      (CVar f _, args) =>
        if f == x then
          occurrencesOf x ex
        else
          u64EscapesArgs e x (u64ArgRaw e f args) args
      _ => occurrencesOf x ex

u64EscapesBlock : Emit -> String -> Bool -> List CStmt -> Int
u64EscapesBlock e x raw0 xs0 = go raw0 xs0
  where
    go raw [CSExpr ex] = u64Escapes e x raw ex
    go _ ((CSExpr ex) :: rest) = u64Escapes e x False ex + go False rest
    go raw ((CSLet _ (PVar y a bid) ex) :: rest) = match ex
      CLam _ _ =>
        occurrencesOf x (CBlock (CSLet False (PVar y a bid) ex :: rest))
      _ =>
        u64Escapes e x (u64Shaped e ex) ex + (if y == x then 0 else go raw rest)
    go raw ((CSLet _ pat ex) :: rest) =
      u64Escapes e x False ex
        + (if contains x (patBinders pat) then 0 else go raw rest)
    go raw ((CSAssign y ex) :: rest) =
      u64Escapes e x False ex + (if y == x then 0 else go raw rest)
    go _ [] = 0

u64EscapesWords : Emit -> String -> List CExpr -> Int
u64EscapesWords e x es = u64EscapesArgs e x [] es

u64EscapesArgs : Emit -> String -> List Bool -> List CExpr -> Int
u64EscapesArgs e x xs0 xs1 = go xs0 xs1
  where
    go (r :: rs) (a :: as_) = u64Escapes e x r a + go rs as_
    go [] (a :: as_) = u64Escapes e x False a + go [] as_
    go _ [] = 0

-- which arguments of a call of `f` are read as payloads: a kernel's U64
-- operands (directly or through its `u64` wrapper), and a raw worker's U64
-- positions.
u64ArgRaw : Emit -> String -> List CExpr -> List Bool
u64ArgRaw e f args =
  let key = runtimeName e f
  let n = lengthS args
  if key == "u64TruncateToInt" && n == 1 then
    [True]
  else if isW64RawKernel key n then
    u64KernelArgRaw key
  else match rawWorkerCall e f n
    Some (_, RawWorker _ ks _) => map (k => sameRawKind k RawU64) ks
    None => []

u64KernelArgRaw : String -> List Bool
u64KernelArgRaw "u64Truncate" = [False]
u64KernelArgRaw "i64FromBits" = [True]
u64KernelArgRaw "i64ToBits" = [True]
u64KernelArgRaw "u64ShiftLeft" = [True, False]
u64KernelArgRaw "u64ShiftRight" = [True, False]
u64KernelArgRaw _ = [True, True]

-- is `ex` computed as a payload wherever it is bound (the syntactic half of
-- `staticIsU64`, for the analysis, which has no env)?
u64Shaped : Emit -> CExpr -> Bool
u64Shaped _ (CLit (LU64 _ _)) = True
u64Shaped _ (CVar _ _) = True
u64Shaped _ (CBinPrim op _ _ tag _) = isU64Head tag && isArithOp op
u64Shaped e (CIf _ t f) = u64Shaped e t && u64Shaped e f
u64Shaped e ex = match flattenApp ex []
  (CVar f _, args) =>
    if isU64RawKernel (runtimeName e f) (lengthS args) then
      True
    else
      isSome (rawWorkerReturning e f (lengthS args) RawU64)
  _ => False

-- every free occurrence of `x` in `ex`.
occurrencesOf : String -> CExpr -> Int
occurrencesOf x ex = lengthS (filterList (== x) (freeVars [] ex))

-- the kernels `emitU64Raw` computes on payloads whose result is a `U64`, at their
-- full arity.
isU64RawKernel : String -> Int -> Bool
isU64RawKernel "u64Truncate" n = n == 1
isU64RawKernel "i64ToBits" n = n == 1
isU64RawKernel f n =
  n == 2
    && contains f [
      "u64BitAnd", "u64BitOr", "u64BitXor", "u64ShiftLeft", "u64ShiftRight",
      "u64MulHigh"
    ]

-- every kernel `emitU64Raw` computes on payloads: the U64-valued ones and
-- `i64FromBits`, whose result is an I64.
export
isW64RawKernel : String -> Int -> Bool
isW64RawKernel f n = isU64RawKernel f n || f == "i64FromBits" && n == 1

-- a local whose binding is a Float, boxed (LTFloat) or in a double (LTFloatU).
varIsKnownFloat : OrdMap (String, LTy) -> String -> Bool
varIsKnownFloat env x = match omLookup x env
  Some (_, LTFloat) => True
  Some (_, LTFloatU) => True
  Some (_, LTFloatS) => True
  _ => False

-- Is `ex` a Float that `emitFloatD` computes in a double without first
-- emitting it as a boxed word: a Float literal, a Float local, or arithmetic
-- typecheck stamped Float?  Where the fused path starts: any other Float (a
-- call's result, a field) arrives boxed and takes the boxing path.
export
computesAsDouble : OrdMap (String, LTy) -> CExpr -> Bool
computesAsDouble _ (CLit (LFloat _)) = True
computesAsDouble env (CVar x _) = varIsKnownFloat env x
computesAsDouble _ (CBinPrim op _ _ tag _) =
  isArithOp op && scalarTagIsFloat tag
computesAsDouble _ _ = False

public export data FloatCall =
  | FromInt CExpr
  | FromNative NativeCall (List CExpr)
  | FromWorker String RawWorker (List CExpr)

export
floatCallOf : Emit -> OrdMap (String, LTy) -> CExpr -> Option FloatCall
floatCallOf e env ex = match appParts ex
  (CVar f _, args, _) if not (isLocal env f) => match (runtimeName e f, args)
    ("intToFloat", [a]) => Some (FromInt a)
    (name, _) => match floatNative e f name (lengthS args)
      Some plan => Some (FromNative plan args)
      None =>
        map
          ((sym, w) => FromWorker sym w args)
          (rawWorkerReturning e f (lengthS args) RawF64B)
  _ => None

-- the native call plan of extern [f], runtime name [name], when it returns a
-- double for [n] arguments.
floatNative : Emit -> String -> String -> Int -> Option NativeCall
floatNative e f name n =
  if isAnyExtern e f then match emitterCall name
    Ok (Some plan) =>
      if plan.result == BoxFloat && plan.shape.loweredCoreArity == n then
        Some plan
      else
        None
    _ => None
  else
    None

-- Whether some leaf that gives [ex] its value is computed as a double, so that
-- emitting [ex] as a word would box it.  [env]'s registers are not read, only
-- which locals it holds and which of them are doubles.
export
floatComputes : Emit -> OrdMap (String, LTy) -> CExpr -> Bool
floatComputes e env0 ex0 = go env0 ex0
  where
    go _ (CLit (LFloat _)) = True
    go env (CVar x _) = match omLookup x env
      Some (_, LTFloatU) => True
      Some (_, LTFloatS) => True
      _ => False
    go _ (CBinPrim op _ _ tag _) = isArithOp op && scalarTagIsFloat tag
    go _ (CUnOp "-" _ tag _) = scalarTagIsFloat tag
    go env (CIf _ t f) = go env t || go env f
    go env (CDecision _ arms _) = any (goArm env) arms
    go env (CLet False (PVar x a bid) rhs body) = match rhs
      CLam _ _ => False
      _ => go (letLocals e (PVar x a bid) rhs env) body
    go env (CBlock stmts) = match lastStmtExpr stmts
      Some last => go (stmtsLocals e stmts env) last
      None => False
    go env ex = isSome (floatCallOf e env ex)
    goArm env (CArm pat guards body) =
      go
        (fold
          (acc x => wordLocal x acc)
          (patsLocals [pat] env)
          (flatMap guardBinders guards))
        body
    goArm _ (CArmAlt _ _ _) = False

-- which arguments of a call of `f` under the locals [env] are read as a double: the
-- Float positions of a raw worker that keeps no box, and the Float operands of the
-- C runtime.  A local function reads each as a word.
export
argDoubles : Emit -> OrdMap (String, LTy) -> String -> Int -> List Bool
argDoubles e env f n =
  if isLocal env f then
    []
  else match rawWorkerCall e f n
    Some (_, RawWorker _ kinds _) => map (sameRawKind RawF64) kinds
    None =>
      let name = runtimeName e f
      if not (isAnyExtern e f) then
        []
      else if name == "floatToInt" then
        [True]
      else match emitterCall name
        Ok (Some plan) => map (== UnboxFloat) plan.arguments
        _ => []

-- the register of a local held as a double.
export
floatVarReg : OrdMap (String, LTy) -> CExpr -> Option String
floatVarReg env (CVar x _) = match omLookup x env
  Some (reg, LTFloatU) => Some reg
  Some (reg, LTFloatS) => Some reg
  _ => None
floatVarReg _ _ = None

-- arithmetic preserves operand type (well-typed: both operands share a type).
-- SHARED-FLOAT-RESIDUAL §3(C): [tag] is the typecheck-stamped scalar type of this
-- arithmetic node (a supported primitive tag, or ""; from CBinPrim's RScalar route). When it is
-- "Float" (fieldNameToLTy → LTFloat) route to the float path whatever the
-- operands are; an absent tag (an untyped program) leaves it to the operands.
export
scalarTagIsFloat : String -> Bool
scalarTagIsFloat tag = match fieldNameToLTy tag
  Some LTFloat => True
  _ => False

-- #2356: the POSITIVE Int witness — typecheck stamped `RScalar "Int"` on this node
-- because the operand mono grounded to concrete `Int` (resolveArithSite for
-- arithmetic, stampOpRouteVal for comparison). It is a
-- string equality on the stamp and NOT a test on the operands' LTy: `LTInt` is this
-- emitter's default for an operand whose type it could not recover, so keying an
-- inline `icmp` on LTy would order boxed String/Float heap addresses.  An empty or
-- any other tag leaves the comparison on the runtime-discriminated path.
-- A fixed-width head (`U8`/`U16`/`U32`) is a witness too: its value is a tagged
-- Int word held in `0 .. 2^n - 1`, never negative, so the signed word compare
-- orders it exactly as `Int` does; and so is `I32`, held sign-extended.  A `Char`
-- is the immediate `(cp << 1) | 1` (runtime mdk_char_from_code), monotone in cp.
export
scalarTagIsInt : String -> Bool
scalarTagIsInt tag = tag == "Int" || tag == "Char" || isTaggedFixedHead tag

-- True when `ex` is a record field ACCESS of a declared-Float field.  Used ONLY to
-- route arith to the float path (emitFloatArith unboxes the boxed-float field word
-- in emitFloatD) — `r.dx + r.dy` over Float fields otherwise defaulted both
-- operands to LTInt (emitFieldAccess always returns LTInt) and did INTEGER arith on
-- boxed-float pointers → garbage.  Scoped to the arith ROUTING decision (no change
-- to emitFieldAccess's returned LTy), so field accesses flowing elsewhere — e.g.
-- arg-tag dispatch — keep LTInt and the emitter's own self-compile is unperturbed.
export
isFloatFieldAccess : Emit -> CExpr -> Bool
isFloatFieldAccess e (CFieldAccess _ _ recName ord) =
  isFloatFieldOrdinal e recName ord
isFloatFieldAccess _ _ = False

-- Is field `ord` of record `recName` declared Float?  The record and ordinal are
-- the lowering's stamp, so two records that share a label at different
-- positions route float arithmetic by the receiver's actual record.
isFloatFieldOrdinal : Emit -> String -> Int -> Bool
isFloatFieldOrdinal e recName ord =
  if ord < 0 then
    False
  else
    let tns = ctorFieldTypeNamesOf e recName
    ord < listLen tns && nthStr tns ord == "Float"

-- [env] with a local that is held as a word, or whose value is not known to be a
-- double.
export
wordLocal : String -> OrdMap (String, LTy) -> OrdMap (String, LTy)
wordLocal x env = omInsert x ("", LTUnknown) env

export
patsLocals : List Pat -> OrdMap (String, LTy) -> OrdMap (String, LTy)
patsLocals pats env =
  fold (acc x => wordLocal x acc) env (flatMap patBinders pats)

export
letLocals : Emit -> Pat -> CExpr -> OrdMap (String, LTy) -> OrdMap (String, LTy)
letLocals e (PVar x _ _) rhs env =
  if floatComputes e env rhs then
    omInsert x ("", LTFloatU) env
  else
    wordLocal x env
letLocals _ pat _ env = patsLocals [pat] env

export
stmtsLocals : Emit -> List CStmt -> OrdMap (String, LTy) -> OrdMap (String, LTy)
stmtsLocals e stmts env0 = fold step env0 stmts
  where
    step env (CSLet _ pat rhs) = letLocals e pat rhs env
    step env (CSAssign x _) = wordLocal x env
    step env (CSExpr _) = env
# DESUGAR
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorFieldTypeNamesOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "isAnyExtern" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isArithOp" false) (mem "isCmpOp" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "nthStr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "rawWorkerRet" false) (mem "rawWorkerCall" false) (mem "rawWorkerReturning" false) (mem "rawWorkerReturning32" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "fieldNameToLTy" false) (mem "LTy" true) (mem "isLocal" false) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindOfHead" false) (mem "sameRawKind" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeArgument" true) (mem "NativeResult" true) (mem "NativeCall" false) (mem "emitterCall" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false) (mem "lengthS" false) (mem "freeVars" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "BinderId" true) (mem "isU64Head" false) (mem "isI32Head" false) (mem "isBoxed64Head" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CStmt" true) (mem "CArm" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "contains" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "staticIsU64" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "staticIsU64" ((PVar "e") (PVar "env") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CLit" (PCon "LU64" PWild PWild))) (EVar "True")) (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64U"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64"))) () (EVar "True")) (arm PWild () (EVar "False")))) (clause ((PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op")))) (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "&&" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EVar "False") (EIf (EApp (EApp (EVar "isU64RawKernel") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "lengthS") (EVar "args"))) (EVar "True") (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawU64")))))) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "isW32Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isW32Head" ((PVar "tag")) (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "U32"))) (EApp (EVar "isI32Head") (EVar "tag"))))
(DTypeSig true "isTruncate32" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTruncate32" ((PVar "f")) (EBinOp "||" (EBinOp "==" (EVar "f") (ELit (LString "u32Truncate"))) (EBinOp "==" (EVar "f") (ELit (LString "i32Truncate")))))
(DTypeSig true "mayBeFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "Bool"))))
(DFunDef false "mayBeFloat" ((PVar "e") (PCon "BinderId" PWild (PVar "n"))) (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EFieldAccess (EVar "e") "binderRows")) (arm (PCon "Some" (PVar "row")) () (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTFloat")) (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTValue")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "isFloatLit" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isFloatLit" ((PCon "CLit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "isFloatLit" (PWild) (EVar "False"))
(DTypeSig true "floatLetBudget" (TyCon "Int"))
(DFunDef false "floatLetBudget" () (ELit (LInt 400)))
(DTypeSig true "static32Kind" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "RawKind")))))
(DFunDef false "static32Kind" ((PVar "e") (PVar "env") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTU32U"))) () (EVar "RawU32")) (arm (PCon "Some" (PTuple PWild (PCon "LTI32U"))) () (EVar "RawI32")) (arm PWild () (EVar "RawWord")))) (clause ((PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "rawKindOfHead32") (EVar "tag")) (EVar "RawWord"))) (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "go") (EVar "t"))) (DoExpr (EIf (EApp (EApp (EVar "sameRawKind") (EVar "k")) (EApp (EVar "go") (EVar "f"))) (EVar "k") (EVar "RawWord"))))) (clause ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EVar "RawWord") (EIf (EApp (EVar "isTruncate32") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EIf (EBinOp "==" (EApp (EVar "lengthS") (EVar "args")) (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f")) (ELit (LString "i32Truncate"))) (EVar "RawI32") (EVar "RawU32")) (EVar "RawWord")) (EMatch (EApp (EApp (EApp (EVar "rawWorkerReturning32") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PTuple PWild (PVar "w"))) () (EApp (EVar "rawWorkerRet") (EVar "w"))) (arm (PCon "None") () (EVar "RawWord")))))) (arm PWild () (EVar "RawWord")))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig false "rawKindOfHead32" (TyFun (TyCon "String") (TyCon "RawKind")))
(DFunDef false "rawKindOfHead32" ((PVar "tag")) (EIf (EApp (EVar "isW32Head") (EVar "tag")) (EApp (EVar "rawKindOfHead") (EVar "tag")) (EVar "RawWord")))
(DTypeSig true "u64Escapes" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Int"))))))
(DFunDef false "u64Escapes" ((PVar "e") (PVar "x") (PVar "raw0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "raw") (PCon "CVar" (PVar "y") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EVar "raw"))) (ELit (LInt 1)) (ELit (LInt 0)))) (clause (PWild (PCon "CLit" PWild)) (ELit (LInt 0))) (clause (PWild (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EBlock (DoLet false false (PVar "inner") (EBinOp "&&" (EApp (EVar "isBoxed64Head") (EVar "tag")) (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "go") (EVar "inner")) (EVar "l")) (EApp (EApp (EVar "go") (EVar "inner")) (EVar "r")))))) (clause ((PVar "raw") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "+" (EBinOp "+" (EApp (EApp (EVar "go") (EVar "False")) (EVar "c")) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "t"))) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "f")))) (clause ((PVar "raw") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") (PVar "a") (PVar "bid")) (PVar "e1") (PVar "e2"))) (EMatch (EVar "e1") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "y")) (EVar "a")) (EVar "bid"))) (EVar "e1")) (EVar "e2")))) (arm PWild () (EBinOp "+" (EApp (EApp (EVar "go") (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "e1"))) (EVar "e1")) (EIf (EBinOp "==" (EVar "y") (EVar "x")) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "e2"))))))) (clause ((PVar "raw") (PCon "CLet" (PCon "False") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBinOp "+" (EApp (EApp (EVar "go") (EVar "False")) (EVar "e1")) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EApp (EVar "patBinders") (EVar "pat"))) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "e2"))))) (clause ((PVar "raw") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "u64EscapesBlock") (EVar "e")) (EVar "x")) (EVar "raw")) (EVar "stmts"))) (clause (PWild (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "u64EscapesWords") (EVar "e")) (EVar "x")) (EVar "es"))) (clause (PWild (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "u64EscapesWords") (EVar "e")) (EVar "x")) (EVar "es"))) (clause (PWild (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "u64EscapesWords") (EVar "e")) (EVar "x")) (EVar "es"))) (clause (PWild (PCon "CUnOp" PWild (PVar "a") PWild PWild)) (EApp (EApp (EVar "go") (EVar "False")) (EVar "a"))) (clause ((PVar "_raw") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EBinOp "==" (EVar "f") (EVar "x")) (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "u64EscapesArgs") (EVar "e")) (EVar "x")) (EApp (EApp (EApp (EVar "u64ArgRaw") (EVar "e")) (EVar "f")) (EVar "args"))) (EVar "args")))) (arm PWild () (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EVar "ex"))))))) (EApp (EApp (EVar "go") (EVar "raw0")) (EVar "ex0"))))
(DTypeSig false "u64EscapesBlock" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int"))))))
(DFunDef false "u64EscapesBlock" ((PVar "e") (PVar "x") (PVar "raw0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "raw") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "raw")) (EVar "ex"))) (clause (PWild (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "ex")) (EApp (EApp (EVar "go") (EVar "False")) (EVar "rest")))) (clause ((PVar "raw") (PCons (PCon "CSLet" PWild (PCon "PVar" (PVar "y") (PVar "a") (PVar "bid")) (PVar "ex")) (PVar "rest"))) (EMatch (EVar "ex") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EApp (EVar "CBlock") (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "y")) (EVar "a")) (EVar "bid"))) (EVar "ex")) (EVar "rest"))))) (arm PWild () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "ex"))) (EVar "ex")) (EIf (EBinOp "==" (EVar "y") (EVar "x")) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "rest"))))))) (clause ((PVar "raw") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "ex")) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EApp (EVar "patBinders") (EVar "pat"))) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "rest"))))) (clause ((PVar "raw") (PCons (PCon "CSAssign" (PVar "y") (PVar "ex")) (PVar "rest"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "ex")) (EIf (EBinOp "==" (EVar "y") (EVar "x")) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "rest"))))) (clause (PWild (PList)) (ELit (LInt 0))))) (EApp (EApp (EVar "go") (EVar "raw0")) (EVar "xs0"))))
(DTypeSig false "u64EscapesWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int")))))
(DFunDef false "u64EscapesWords" ((PVar "e") (PVar "x") (PVar "es")) (EApp (EApp (EApp (EApp (EVar "u64EscapesArgs") (EVar "e")) (EVar "x")) (EListLit)) (EVar "es")))
(DTypeSig false "u64EscapesArgs" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int"))))))
(DFunDef false "u64EscapesArgs" ((PVar "e") (PVar "x") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "r") (PVar "rs")) (PCons (PVar "a") (PVar "as_"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "r")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "rs")) (EVar "as_")))) (clause ((PList) (PCons (PVar "a") (PVar "as_"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "a")) (EApp (EApp (EVar "go") (EListLit)) (EVar "as_")))) (clause (PWild (PList)) (ELit (LInt 0))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "u64ArgRaw" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "Bool"))))))
(DFunDef false "u64ArgRaw" ((PVar "e") (PVar "f") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "key") (ELit (LString "u64TruncateToInt"))) (EBinOp "==" (EVar "n") (ELit (LInt 1)))) (EListLit (EVar "True")) (EIf (EApp (EApp (EVar "isW64RawKernel") (EVar "key")) (EVar "n")) (EApp (EVar "u64KernelArgRaw") (EVar "key")) (EMatch (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n")) (arm (PCon "Some" (PTuple PWild (PCon "RawWorker" PWild (PVar "ks") PWild))) () (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "sameRawKind") (EVar "k")) (EVar "RawU64")))) (EVar "ks"))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "u64KernelArgRaw" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Bool"))))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "u64Truncate"))) (EListLit (EVar "False")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "i64FromBits"))) (EListLit (EVar "True")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "i64ToBits"))) (EListLit (EVar "True")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "u64ShiftLeft"))) (EListLit (EVar "True") (EVar "False")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "u64ShiftRight"))) (EListLit (EVar "True") (EVar "False")))
(DFunDef false "u64KernelArgRaw" (PWild) (EListLit (EVar "True") (EVar "True")))
(DTypeSig false "u64Shaped" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "u64Shaped" (PWild (PCon "CLit" (PCon "LU64" PWild PWild))) (EVar "True"))
(DFunDef false "u64Shaped" (PWild (PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "u64Shaped" (PWild (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op"))))
(DFunDef false "u64Shaped" ((PVar "e") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "&&" (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "t")) (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "f"))))
(DFunDef false "u64Shaped" ((PVar "e") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isU64RawKernel") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "lengthS") (EVar "args"))) (EVar "True") (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawU64"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "occurrencesOf" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "occurrencesOf" ((PVar "x") (PVar "ex")) (EApp (EVar "lengthS") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "freeVars") (EListLit)) (EVar "ex")))))
(DTypeSig false "isU64RawKernel" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isU64RawKernel" ((PLit (LString "u64Truncate")) (PVar "n")) (EBinOp "==" (EVar "n") (ELit (LInt 1))))
(DFunDef false "isU64RawKernel" ((PLit (LString "i64ToBits")) (PVar "n")) (EBinOp "==" (EVar "n") (ELit (LInt 1))))
(DFunDef false "isU64RawKernel" ((PVar "f") (PVar "n")) (EBinOp "&&" (EBinOp "==" (EVar "n") (ELit (LInt 2))) (EApp (EApp (EVar "contains") (EVar "f")) (EListLit (ELit (LString "u64BitAnd")) (ELit (LString "u64BitOr")) (ELit (LString "u64BitXor")) (ELit (LString "u64ShiftLeft")) (ELit (LString "u64ShiftRight")) (ELit (LString "u64MulHigh"))))))
(DTypeSig true "isW64RawKernel" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isW64RawKernel" ((PVar "f") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "isU64RawKernel") (EVar "f")) (EVar "n")) (EBinOp "&&" (EBinOp "==" (EVar "f") (ELit (LString "i64FromBits"))) (EBinOp "==" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "varIsKnownFloat" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "varIsKnownFloat" ((PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloat"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatU"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "computesAsDouble" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "computesAsDouble" (PWild (PCon "CLit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "computesAsDouble" ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "varIsKnownFloat") (EVar "env")) (EVar "x")))
(DFunDef false "computesAsDouble" (PWild (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "scalarTagIsFloat") (EVar "tag"))))
(DFunDef false "computesAsDouble" (PWild PWild) (EVar "False"))
(DData Public "FloatCall" () ((variant "FromInt" (ConPos (TyCon "CExpr"))) (variant "FromNative" (ConPos (TyCon "NativeCall") (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "FromWorker" (ConPos (TyCon "String") (TyCon "RawWorker") (TyApp (TyCon "List") (TyCon "CExpr"))))) ())
(DTypeSig true "floatCallOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "FloatCall"))))))
(DFunDef false "floatCallOf" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f"))))) (EMatch (ETuple (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f")) (EVar "args")) (arm (PTuple (PLit (LString "intToFloat")) (PList (PVar "a"))) () (EApp (EVar "Some") (EApp (EVar "FromInt") (EVar "a")))) (arm (PTuple (PVar "name") PWild) () (EMatch (EApp (EApp (EApp (EApp (EVar "floatNative") (EVar "e")) (EVar "f")) (EVar "name")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PVar "plan")) () (EApp (EVar "Some") (EApp (EApp (EVar "FromNative") (EVar "plan")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "sym") (PVar "w"))) (EApp (EApp (EApp (EVar "FromWorker") (EVar "sym")) (EVar "w")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawF64B")))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "floatNative" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "NativeCall")))))))
(DFunDef false "floatNative" ((PVar "e") (PVar "f") (PVar "name") (PVar "n")) (EIf (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "f")) (EMatch (EApp (EVar "emitterCall") (EVar "name")) (arm (PCon "Ok" (PCon "Some" (PVar "plan"))) () (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "plan") "result") (EVar "BoxFloat")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "plan") "shape") "loweredCoreArity") (EVar "n"))) (EApp (EVar "Some") (EVar "plan")) (EVar "None"))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig true "floatComputes" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "floatComputes" ((PVar "e") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CLit" (PCon "LFloat" PWild))) (EVar "True")) (clause ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatU"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EVar "True")) (arm PWild () (EVar "False")))) (clause (PWild (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "scalarTagIsFloat") (EVar "tag")))) (clause (PWild (PCon "CUnOp" (PLit (LString "-")) PWild (PVar "tag") PWild)) (EApp (EVar "scalarTagIsFloat") (EVar "tag"))) (clause ((PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (clause ((PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "any") (EApp (EVar "goArm") (EVar "env"))) (EVar "arms"))) (clause ((PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") (PVar "a") (PVar "bid")) (PVar "rhs") (PVar "body"))) (EMatch (EVar "rhs") (arm (PCon "CLam" PWild PWild) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "letLocals") (EVar "e")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "a")) (EVar "bid"))) (EVar "rhs")) (EVar "env"))) (EVar "body"))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "stmtsLocals") (EVar "e")) (EVar "stmts")) (EVar "env"))) (EVar "last"))) (arm (PCon "None") () (EVar "False")))) (clause ((PVar "env") (PVar "ex")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "floatCallOf") (EVar "e")) (EVar "env")) (EVar "ex"))))) (lgb "goArm" (clause ((PVar "env") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "acc")))) (EApp (EApp (EVar "patsLocals") (EListLit (EVar "pat"))) (EVar "env"))) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards")))) (EVar "body"))) (clause (PWild (PCon "CArmAlt" PWild PWild PWild)) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ex0"))))
(DTypeSig true "argDoubles" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool")))))))
(DFunDef false "argDoubles" ((PVar "e") (PVar "env") (PVar "f") (PVar "n")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EListLit) (EMatch (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n")) (arm (PCon "Some" (PTuple PWild (PCon "RawWorker" PWild (PVar "kinds") PWild))) () (EApp (EApp (EVar "map") (EApp (EVar "sameRawKind") (EVar "RawF64"))) (EVar "kinds"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "f"))) (EListLit) (EIf (EBinOp "==" (EVar "name") (ELit (LString "floatToInt"))) (EListLit (EVar "True")) (EMatch (EApp (EVar "emitterCall") (EVar "name")) (arm (PCon "Ok" (PCon "Some" (PVar "plan"))) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "UnboxFloat")))) (EFieldAccess (EVar "plan") "arguments"))) (arm PWild () (EListLit)))))))))))
(DTypeSig true "floatVarReg" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "floatVarReg" ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatU"))) () (EApp (EVar "Some") (EVar "reg"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (EApp (EVar "Some") (EVar "reg"))) (arm PWild () (EVar "None"))))
(DFunDef false "floatVarReg" (PWild PWild) (EVar "None"))
(DTypeSig true "scalarTagIsFloat" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "scalarTagIsFloat" ((PVar "tag")) (EMatch (EApp (EVar "fieldNameToLTy") (EVar "tag")) (arm (PCon "Some" (PCon "LTFloat")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "scalarTagIsInt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "scalarTagIsInt" ((PVar "tag")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EBinOp "==" (EVar "tag") (ELit (LString "Char")))) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))))
(DTypeSig true "isFloatFieldAccess" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isFloatFieldAccess" ((PVar "e") (PCon "CFieldAccess" PWild PWild (PVar "recName") (PVar "ord"))) (EApp (EApp (EApp (EVar "isFloatFieldOrdinal") (EVar "e")) (EVar "recName")) (EVar "ord")))
(DFunDef false "isFloatFieldAccess" (PWild PWild) (EVar "False"))
(DTypeSig false "isFloatFieldOrdinal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isFloatFieldOrdinal" ((PVar "e") (PVar "recName") (PVar "ord")) (EIf (EBinOp "<" (EVar "ord") (ELit (LInt 0))) (EVar "False") (EBlock (DoLet false false (PVar "tns") (EApp (EApp (EVar "ctorFieldTypeNamesOf") (EVar "e")) (EVar "recName"))) (DoExpr (EBinOp "&&" (EBinOp "<" (EVar "ord") (EApp (EVar "listLen") (EVar "tns"))) (EBinOp "==" (EApp (EApp (EVar "nthStr") (EVar "tns")) (EVar "ord")) (ELit (LString "Float"))))))))
(DTypeSig true "wordLocal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "wordLocal" ((PVar "x") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EVar "LTUnknown"))) (EVar "env")))
(DTypeSig true "patsLocals" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "patsLocals" ((PVar "pats") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "acc")))) (EVar "env")) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))))
(DTypeSig true "letLocals" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "letLocals" ((PVar "e") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs") (PVar "env")) (EIf (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "env")) (EVar "rhs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EVar "LTFloatU"))) (EVar "env")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "env"))))
(DFunDef false "letLocals" (PWild (PVar "pat") PWild (PVar "env")) (EApp (EApp (EVar "patsLocals") (EListLit (EVar "pat"))) (EVar "env")))
(DTypeSig true "stmtsLocals" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "stmtsLocals" ((PVar "e") (PVar "stmts") (PVar "env0")) (ELetGroup ((lgb "step" (clause ((PVar "env") (PCon "CSLet" PWild (PVar "pat") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "letLocals") (EVar "e")) (EVar "pat")) (EVar "rhs")) (EVar "env"))) (clause ((PVar "env") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "env"))) (clause ((PVar "env") (PCon "CSExpr" PWild)) (EVar "env")))) (EApp (EApp (EApp (EVar "fold") (EVar "step")) (EVar "env0")) (EVar "stmts"))))
# MARK
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorFieldTypeNamesOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "isAnyExtern" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isArithOp" false) (mem "isCmpOp" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "nthStr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "rawWorkerRet" false) (mem "rawWorkerCall" false) (mem "rawWorkerReturning" false) (mem "rawWorkerReturning32" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "fieldNameToLTy" false) (mem "LTy" true) (mem "isLocal" false) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindOfHead" false) (mem "sameRawKind" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeArgument" true) (mem "NativeResult" true) (mem "NativeCall" false) (mem "emitterCall" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false) (mem "lengthS" false) (mem "freeVars" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "BinderId" true) (mem "isU64Head" false) (mem "isI32Head" false) (mem "isBoxed64Head" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CStmt" true) (mem "CArm" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "contains" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "staticIsU64" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "staticIsU64" ((PVar "e") (PVar "env") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CLit" (PCon "LU64" PWild PWild))) (EVar "True")) (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64U"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64"))) () (EVar "True")) (arm PWild () (EVar "False")))) (clause ((PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op")))) (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "&&" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EVar "False") (EIf (EApp (EApp (EVar "isU64RawKernel") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "lengthS") (EVar "args"))) (EVar "True") (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawU64")))))) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "isW32Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isW32Head" ((PVar "tag")) (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "U32"))) (EApp (EVar "isI32Head") (EVar "tag"))))
(DTypeSig true "isTruncate32" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTruncate32" ((PVar "f")) (EBinOp "||" (EBinOp "==" (EVar "f") (ELit (LString "u32Truncate"))) (EBinOp "==" (EVar "f") (ELit (LString "i32Truncate")))))
(DTypeSig true "mayBeFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyCon "Bool"))))
(DFunDef false "mayBeFloat" ((PVar "e") (PCon "BinderId" PWild (PVar "n"))) (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EFieldAccess (EVar "e") "binderRows")) (arm (PCon "Some" (PVar "row")) () (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTFloat")) (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTValue")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "isFloatLit" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isFloatLit" ((PCon "CLit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "isFloatLit" (PWild) (EVar "False"))
(DTypeSig true "floatLetBudget" (TyCon "Int"))
(DFunDef false "floatLetBudget" () (ELit (LInt 400)))
(DTypeSig true "static32Kind" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "RawKind")))))
(DFunDef false "static32Kind" ((PVar "e") (PVar "env") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTU32U"))) () (EVar "RawU32")) (arm (PCon "Some" (PTuple PWild (PCon "LTI32U"))) () (EVar "RawI32")) (arm PWild () (EVar "RawWord")))) (clause ((PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "rawKindOfHead32") (EVar "tag")) (EVar "RawWord"))) (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "go") (EVar "t"))) (DoExpr (EIf (EApp (EApp (EVar "sameRawKind") (EVar "k")) (EApp (EVar "go") (EVar "f"))) (EVar "k") (EVar "RawWord"))))) (clause ((PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EVar "RawWord") (EIf (EApp (EVar "isTruncate32") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EIf (EBinOp "==" (EApp (EVar "lengthS") (EVar "args")) (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f")) (ELit (LString "i32Truncate"))) (EVar "RawI32") (EVar "RawU32")) (EVar "RawWord")) (EMatch (EApp (EApp (EApp (EVar "rawWorkerReturning32") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PTuple PWild (PVar "w"))) () (EApp (EVar "rawWorkerRet") (EVar "w"))) (arm (PCon "None") () (EVar "RawWord")))))) (arm PWild () (EVar "RawWord")))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig false "rawKindOfHead32" (TyFun (TyCon "String") (TyCon "RawKind")))
(DFunDef false "rawKindOfHead32" ((PVar "tag")) (EIf (EApp (EVar "isW32Head") (EVar "tag")) (EApp (EVar "rawKindOfHead") (EVar "tag")) (EVar "RawWord")))
(DTypeSig true "u64Escapes" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Int"))))))
(DFunDef false "u64Escapes" ((PVar "e") (PVar "x") (PVar "raw0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "raw") (PCon "CVar" (PVar "y") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EVar "raw"))) (ELit (LInt 1)) (ELit (LInt 0)))) (clause (PWild (PCon "CLit" PWild)) (ELit (LInt 0))) (clause (PWild (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EBlock (DoLet false false (PVar "inner") (EBinOp "&&" (EApp (EVar "isBoxed64Head") (EVar "tag")) (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "go") (EVar "inner")) (EVar "l")) (EApp (EApp (EVar "go") (EVar "inner")) (EVar "r")))))) (clause ((PVar "raw") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "+" (EBinOp "+" (EApp (EApp (EVar "go") (EVar "False")) (EVar "c")) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "t"))) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "f")))) (clause ((PVar "raw") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") (PVar "a") (PVar "bid")) (PVar "e1") (PVar "e2"))) (EMatch (EVar "e1") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "y")) (EVar "a")) (EVar "bid"))) (EVar "e1")) (EVar "e2")))) (arm PWild () (EBinOp "+" (EApp (EApp (EVar "go") (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "e1"))) (EVar "e1")) (EIf (EBinOp "==" (EVar "y") (EVar "x")) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "e2"))))))) (clause ((PVar "raw") (PCon "CLet" (PCon "False") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBinOp "+" (EApp (EApp (EVar "go") (EVar "False")) (EVar "e1")) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EApp (EVar "patBinders") (EVar "pat"))) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "e2"))))) (clause ((PVar "raw") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "u64EscapesBlock") (EVar "e")) (EVar "x")) (EVar "raw")) (EVar "stmts"))) (clause (PWild (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "u64EscapesWords") (EVar "e")) (EVar "x")) (EVar "es"))) (clause (PWild (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "u64EscapesWords") (EVar "e")) (EVar "x")) (EVar "es"))) (clause (PWild (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "u64EscapesWords") (EVar "e")) (EVar "x")) (EVar "es"))) (clause (PWild (PCon "CUnOp" PWild (PVar "a") PWild PWild)) (EApp (EApp (EVar "go") (EVar "False")) (EVar "a"))) (clause ((PVar "_raw") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EBinOp "==" (EVar "f") (EVar "x")) (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "u64EscapesArgs") (EVar "e")) (EVar "x")) (EApp (EApp (EApp (EVar "u64ArgRaw") (EVar "e")) (EVar "f")) (EVar "args"))) (EVar "args")))) (arm PWild () (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EVar "ex"))))))) (EApp (EApp (EVar "go") (EVar "raw0")) (EVar "ex0"))))
(DTypeSig false "u64EscapesBlock" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int"))))))
(DFunDef false "u64EscapesBlock" ((PVar "e") (PVar "x") (PVar "raw0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "raw") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "raw")) (EVar "ex"))) (clause (PWild (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "ex")) (EApp (EApp (EVar "go") (EVar "False")) (EVar "rest")))) (clause ((PVar "raw") (PCons (PCon "CSLet" PWild (PCon "PVar" (PVar "y") (PVar "a") (PVar "bid")) (PVar "ex")) (PVar "rest"))) (EMatch (EVar "ex") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "occurrencesOf") (EVar "x")) (EApp (EVar "CBlock") (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "y")) (EVar "a")) (EVar "bid"))) (EVar "ex")) (EVar "rest"))))) (arm PWild () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "ex"))) (EVar "ex")) (EIf (EBinOp "==" (EVar "y") (EVar "x")) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "rest"))))))) (clause ((PVar "raw") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "ex")) (EIf (EApp (EApp (EVar "contains") (EVar "x")) (EApp (EVar "patBinders") (EVar "pat"))) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "rest"))))) (clause ((PVar "raw") (PCons (PCon "CSAssign" (PVar "y") (PVar "ex")) (PVar "rest"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "ex")) (EIf (EBinOp "==" (EVar "y") (EVar "x")) (ELit (LInt 0)) (EApp (EApp (EVar "go") (EVar "raw")) (EVar "rest"))))) (clause (PWild (PList)) (ELit (LInt 0))))) (EApp (EApp (EVar "go") (EVar "raw0")) (EVar "xs0"))))
(DTypeSig false "u64EscapesWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int")))))
(DFunDef false "u64EscapesWords" ((PVar "e") (PVar "x") (PVar "es")) (EApp (EApp (EApp (EApp (EVar "u64EscapesArgs") (EVar "e")) (EVar "x")) (EListLit)) (EVar "es")))
(DTypeSig false "u64EscapesArgs" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int"))))))
(DFunDef false "u64EscapesArgs" ((PVar "e") (PVar "x") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "r") (PVar "rs")) (PCons (PVar "a") (PVar "as_"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "r")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "rs")) (EVar "as_")))) (clause ((PList) (PCons (PVar "a") (PVar "as_"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "a")) (EApp (EApp (EVar "go") (EListLit)) (EVar "as_")))) (clause (PWild (PList)) (ELit (LInt 0))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "u64ArgRaw" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "Bool"))))))
(DFunDef false "u64ArgRaw" ((PVar "e") (PVar "f") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "key") (ELit (LString "u64TruncateToInt"))) (EBinOp "==" (EVar "n") (ELit (LInt 1)))) (EListLit (EVar "True")) (EIf (EApp (EApp (EVar "isW64RawKernel") (EVar "key")) (EVar "n")) (EApp (EVar "u64KernelArgRaw") (EVar "key")) (EMatch (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n")) (arm (PCon "Some" (PTuple PWild (PCon "RawWorker" PWild (PVar "ks") PWild))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "sameRawKind") (EVar "k")) (EVar "RawU64")))) (EVar "ks"))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "u64KernelArgRaw" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Bool"))))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "u64Truncate"))) (EListLit (EVar "False")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "i64FromBits"))) (EListLit (EVar "True")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "i64ToBits"))) (EListLit (EVar "True")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "u64ShiftLeft"))) (EListLit (EVar "True") (EVar "False")))
(DFunDef false "u64KernelArgRaw" ((PLit (LString "u64ShiftRight"))) (EListLit (EVar "True") (EVar "False")))
(DFunDef false "u64KernelArgRaw" (PWild) (EListLit (EVar "True") (EVar "True")))
(DTypeSig false "u64Shaped" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "u64Shaped" (PWild (PCon "CLit" (PCon "LU64" PWild PWild))) (EVar "True"))
(DFunDef false "u64Shaped" (PWild (PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "u64Shaped" (PWild (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op"))))
(DFunDef false "u64Shaped" ((PVar "e") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "&&" (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "t")) (EApp (EApp (EVar "u64Shaped") (EVar "e")) (EVar "f"))))
(DFunDef false "u64Shaped" ((PVar "e") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isU64RawKernel") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "lengthS") (EVar "args"))) (EVar "True") (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawU64"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "occurrencesOf" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "occurrencesOf" ((PVar "x") (PVar "ex")) (EApp (EVar "lengthS") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "freeVars") (EListLit)) (EVar "ex")))))
(DTypeSig false "isU64RawKernel" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isU64RawKernel" ((PLit (LString "u64Truncate")) (PVar "n")) (EBinOp "==" (EVar "n") (ELit (LInt 1))))
(DFunDef false "isU64RawKernel" ((PLit (LString "i64ToBits")) (PVar "n")) (EBinOp "==" (EVar "n") (ELit (LInt 1))))
(DFunDef false "isU64RawKernel" ((PVar "f") (PVar "n")) (EBinOp "&&" (EBinOp "==" (EVar "n") (ELit (LInt 2))) (EApp (EApp (EVar "contains") (EVar "f")) (EListLit (ELit (LString "u64BitAnd")) (ELit (LString "u64BitOr")) (ELit (LString "u64BitXor")) (ELit (LString "u64ShiftLeft")) (ELit (LString "u64ShiftRight")) (ELit (LString "u64MulHigh"))))))
(DTypeSig true "isW64RawKernel" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isW64RawKernel" ((PVar "f") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "isU64RawKernel") (EVar "f")) (EVar "n")) (EBinOp "&&" (EBinOp "==" (EVar "f") (ELit (LString "i64FromBits"))) (EBinOp "==" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "varIsKnownFloat" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "varIsKnownFloat" ((PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloat"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatU"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "computesAsDouble" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "computesAsDouble" (PWild (PCon "CLit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "computesAsDouble" ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "varIsKnownFloat") (EVar "env")) (EVar "x")))
(DFunDef false "computesAsDouble" (PWild (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "scalarTagIsFloat") (EVar "tag"))))
(DFunDef false "computesAsDouble" (PWild PWild) (EVar "False"))
(DData Public "FloatCall" () ((variant "FromInt" (ConPos (TyCon "CExpr"))) (variant "FromNative" (ConPos (TyCon "NativeCall") (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "FromWorker" (ConPos (TyCon "String") (TyCon "RawWorker") (TyApp (TyCon "List") (TyCon "CExpr"))))) ())
(DTypeSig true "floatCallOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "FloatCall"))))))
(DFunDef false "floatCallOf" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f"))))) (EMatch (ETuple (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f")) (EVar "args")) (arm (PTuple (PLit (LString "intToFloat")) (PList (PVar "a"))) () (EApp (EVar "Some") (EApp (EVar "FromInt") (EVar "a")))) (arm (PTuple (PVar "name") PWild) () (EMatch (EApp (EApp (EApp (EApp (EVar "floatNative") (EVar "e")) (EVar "f")) (EVar "name")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PVar "plan")) () (EApp (EVar "Some") (EApp (EApp (EVar "FromNative") (EVar "plan")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "sym") (PVar "w"))) (EApp (EApp (EApp (EVar "FromWorker") (EVar "sym")) (EVar "w")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawF64B")))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "floatNative" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "NativeCall")))))))
(DFunDef false "floatNative" ((PVar "e") (PVar "f") (PVar "name") (PVar "n")) (EIf (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "f")) (EMatch (EApp (EVar "emitterCall") (EVar "name")) (arm (PCon "Ok" (PCon "Some" (PVar "plan"))) () (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "plan") "result") (EVar "BoxFloat")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "plan") "shape") "loweredCoreArity") (EVar "n"))) (EApp (EVar "Some") (EVar "plan")) (EVar "None"))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig true "floatComputes" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "floatComputes" ((PVar "e") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CLit" (PCon "LFloat" PWild))) (EVar "True")) (clause ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatU"))) () (EVar "True")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EVar "True")) (arm PWild () (EVar "False")))) (clause (PWild (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") PWild)) (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "scalarTagIsFloat") (EVar "tag")))) (clause (PWild (PCon "CUnOp" (PLit (LString "-")) PWild (PVar "tag") PWild)) (EApp (EVar "scalarTagIsFloat") (EVar "tag"))) (clause ((PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (clause ((PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "any") (EApp (EVar "goArm") (EVar "env"))) (EVar "arms"))) (clause ((PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") (PVar "a") (PVar "bid")) (PVar "rhs") (PVar "body"))) (EMatch (EVar "rhs") (arm (PCon "CLam" PWild PWild) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "letLocals") (EVar "e")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "a")) (EVar "bid"))) (EVar "rhs")) (EVar "env"))) (EVar "body"))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "stmtsLocals") (EVar "e")) (EVar "stmts")) (EVar "env"))) (EVar "last"))) (arm (PCon "None") () (EVar "False")))) (clause ((PVar "env") (PVar "ex")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "floatCallOf") (EVar "e")) (EVar "env")) (EVar "ex"))))) (lgb "goArm" (clause ((PVar "env") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "acc")))) (EApp (EApp (EVar "patsLocals") (EListLit (EVar "pat"))) (EVar "env"))) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards")))) (EVar "body"))) (clause (PWild (PCon "CArmAlt" PWild PWild PWild)) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ex0"))))
(DTypeSig true "argDoubles" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool")))))))
(DFunDef false "argDoubles" ((PVar "e") (PVar "env") (PVar "f") (PVar "n")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EListLit) (EMatch (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n")) (arm (PCon "Some" (PTuple PWild (PCon "RawWorker" PWild (PVar "kinds") PWild))) () (EApp (EApp (EMethodRef "map") (EApp (EVar "sameRawKind") (EVar "RawF64"))) (EVar "kinds"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "f"))) (EListLit) (EIf (EBinOp "==" (EVar "name") (ELit (LString "floatToInt"))) (EListLit (EVar "True")) (EMatch (EApp (EVar "emitterCall") (EVar "name")) (arm (PCon "Ok" (PCon "Some" (PVar "plan"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "UnboxFloat")))) (EFieldAccess (EVar "plan") "arguments"))) (arm PWild () (EListLit)))))))))))
(DTypeSig true "floatVarReg" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "floatVarReg" ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatU"))) () (EApp (EVar "Some") (EVar "reg"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (EApp (EVar "Some") (EVar "reg"))) (arm PWild () (EVar "None"))))
(DFunDef false "floatVarReg" (PWild PWild) (EVar "None"))
(DTypeSig true "scalarTagIsFloat" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "scalarTagIsFloat" ((PVar "tag")) (EMatch (EApp (EVar "fieldNameToLTy") (EVar "tag")) (arm (PCon "Some" (PCon "LTFloat")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "scalarTagIsInt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "scalarTagIsInt" ((PVar "tag")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EBinOp "==" (EVar "tag") (ELit (LString "Char")))) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))))
(DTypeSig true "isFloatFieldAccess" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isFloatFieldAccess" ((PVar "e") (PCon "CFieldAccess" PWild PWild (PVar "recName") (PVar "ord"))) (EApp (EApp (EApp (EVar "isFloatFieldOrdinal") (EVar "e")) (EVar "recName")) (EVar "ord")))
(DFunDef false "isFloatFieldAccess" (PWild PWild) (EVar "False"))
(DTypeSig false "isFloatFieldOrdinal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isFloatFieldOrdinal" ((PVar "e") (PVar "recName") (PVar "ord")) (EIf (EBinOp "<" (EVar "ord") (ELit (LInt 0))) (EVar "False") (EBlock (DoLet false false (PVar "tns") (EApp (EApp (EVar "ctorFieldTypeNamesOf") (EVar "e")) (EVar "recName"))) (DoExpr (EBinOp "&&" (EBinOp "<" (EVar "ord") (EApp (EVar "listLen") (EVar "tns"))) (EBinOp "==" (EApp (EApp (EVar "nthStr") (EVar "tns")) (EVar "ord")) (ELit (LString "Float"))))))))
(DTypeSig true "wordLocal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "wordLocal" ((PVar "x") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EVar "LTUnknown"))) (EVar "env")))
(DTypeSig true "patsLocals" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "patsLocals" ((PVar "pats") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "acc")))) (EVar "env")) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))))
(DTypeSig true "letLocals" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "letLocals" ((PVar "e") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs") (PVar "env")) (EIf (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "env")) (EVar "rhs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (ELit (LString "")) (EVar "LTFloatU"))) (EVar "env")) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "env"))))
(DFunDef false "letLocals" (PWild (PVar "pat") PWild (PVar "env")) (EApp (EApp (EVar "patsLocals") (EListLit (EVar "pat"))) (EVar "env")))
(DTypeSig true "stmtsLocals" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "stmtsLocals" ((PVar "e") (PVar "stmts") (PVar "env0")) (ELetGroup ((lgb "step" (clause ((PVar "env") (PCon "CSLet" PWild (PVar "pat") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "letLocals") (EVar "e")) (EVar "pat")) (EVar "rhs")) (EVar "env"))) (clause ((PVar "env") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "wordLocal") (EVar "x")) (EVar "env"))) (clause ((PVar "env") (PCon "CSExpr" PWild)) (EVar "env")))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (EVar "env0")) (EVar "stmts"))))
