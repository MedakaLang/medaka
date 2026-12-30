# META
source_lines=137
stages=DESUGAR,MARK
# SOURCE
-- The program's functions as a call site reads them: known names, arities,
-- signatures and raw workers.

import backend.emit_support.{appParts, isExactCall}
import backend.llvm_emit_state.{TailDefine, Emit, tailDefineRet}
import backend.llvm_emit_types.{
  LTy, FnSig(..), isLocal, RawKind, RawWorker(..), isRaw32, sameRawKind,
  runtimeLTy
}
import backend.llvm_symbol_names as LN
import backend.trmc_analysis.{lengthS}
import ir.core_ir.{CExpr(..)}
import ir.call_modes.{definedArityOf}
import support.ordmap.{OrdMap, omLookup, omFromNames, omFromPairs, omEmpty}
import support.symbol_encoding.{encodePair}
import support.util.{reverseL}
import types.runtime_types.{RuntimeType(..)}

-- The names of the functions the program defines, over those of other units in
-- [foreign]: `isKnownFn` asks it at every variable and call.

export
installKnownFnMap : Emit -> List String -> OrdMap Unit -> Unit
installKnownFnMap e fns foreign = e.knownFnMap := Some (omFromNames fns foreign)

-- the signature index, read by `sigLookup`; `reverseL` makes the FIRST entry win
-- on a duplicate name, and an entry of [t] wins over [foreign]'s.
export
installSigMap : Emit -> List (String, FnSig) -> OrdMap FnSig -> Unit
installSigMap e t foreign = e.sigMap := Some (omFromPairs (reverseL t) foreign)

-- The defined arity of a callee reached outside an application (a value-position
-- occurrence, a dictionary-routed call), read from the program as `core_ir_lower.stampCallModes`
-- reads it for an application.
export
definedArity : Emit -> CExpr -> Option Int
definedArity e hd = definedArityOf e.arities omEmpty hd

export
isKnownFn : Emit -> String -> Bool
isKnownFn e name = match !e.knownFnMap
  Some m => isSome (omLookup name m)
  None => panic "llvm: knownFnMap read before install (internal error)"

-- Canonicalize a referenced function name to the actual emitted symbol.  An emit
-- driver that runs `mangleUnits` BEFORE `elaborateModules` renames every prelude
-- definition `core__<name>` while `elaborateModules` SYNTHESIZES bare references
-- afterwards.  Such a bare prelude name is absent from the
-- `core__`-keyed known-fn table → it falls through to a closure-load and the emitter
-- aborts `unbound variable '<name>'`.  The repair: a bare name that is not a known fn
-- but whose `core__`-mangled form IS resolves to the mangled symbol.  A name already
-- known (incl. a user `core__`-collision) is returned unchanged, and a genuinely
-- unbound name still falls through to the original gap.
-- Since #2809 the emit drivers elaborate FIRST and mangle the elaborated trees, so a
-- synthesized bare reference is renamed with everything else and is a known fn by the
-- time it reaches here.  Accommodation 12 of the census in
-- `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` SA-10a item 20 (`dce.canonRef`,
-- `wasm_emit.canonFn` and `wasm_reach` carry the mirrored copies); it retires with
-- that census, on a measurement of which callers still reach it.
export
canonFnName : Emit -> String -> String
canonFnName e name =
  if isKnownFn e name then
    name
  else
    let mangled = encodePair "core" name
    if isKnownFn e mangled then mangled else name

-- O(log n) lookup into the program's signature index (`installSigMap`, built
-- once from the stamps at emitProgram).  RUN-EMIT-003: the map is always
-- installed.
export
sigLookup : Emit -> String -> Option FnSig
sigLookup e name = match !e.sigMap
  Some m => omLookup name m
  None => panic "llvm: sigMap read before install (internal error)"

-- the stamped return type of a top-level function; a name that is no function
-- of this program states nothing (the RTValue word).
export
fnRetTy : Emit -> String -> LTy
fnRetTy e name = match sigLookup e name
  Some (FnSig _ rty) => rty
  None => runtimeLTy RTValue

export
rawWorkerRet : RawWorker -> RawKind
rawWorkerRet (RawWorker _ _ r) = r

-- the worker of top-level `f` for a call with `n` arguments, when it has one of
-- exactly that arity: the worker symbol and its shape.
export
rawWorkerCall : Emit -> String -> Int -> Option (String, RawWorker)
rawWorkerCall e f n =
  let name = canonFnName e f
  do
    (RawWorker ar ks r) <- omLookup name !e.rawWorkers
    if ar == n then
      Some (LN.llvmName (LN.LRawWorker name), RawWorker ar ks r)
    else
      None

-- the worker of `f`, when its result is raw of kind `k`.
export
rawWorkerReturning : Emit ->
  String ->
  Int ->
  RawKind ->
  Option (String, RawWorker)
rawWorkerReturning e f n k = do
  (sym, w) <- rawWorkerCall e f n
  if sameRawKind (rawWorkerRet w) k then Some (sym, w) else None

-- the worker of `f` whose result is an `i32` (a U32 or an I32).
export
rawWorkerReturning32 : Emit -> String -> Int -> Option (String, RawWorker)
rawWorkerReturning32 e f n = do
  (sym, w) <- rawWorkerCall e f n
  if isRaw32 (rawWorkerRet w) then Some (sym, w) else None

-- The raw worker the flagged tail call `ex` can transfer to from `self`: that of
-- the function it calls exactly, when both return the same kind.
export
tailWorker : Emit ->
  OrdMap (String, LTy) ->
  TailDefine ->
  CExpr ->
  Option (String, RawWorker, List CExpr)
tailWorker e env self ex = match appParts ex
  (CVar f _, args, mode) =>
    if isExactCall mode && not (isLocal env f) then
      map
        ((sym, w) => (sym, w, args))
        (rawWorkerReturning e f (lengthS args) (tailDefineRet self))
    else
      None
  _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isExactCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TailDefine" false) (mem "Emit" false) (mem "tailDefineRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false) (mem "FnSig" true) (mem "isLocal" false) (mem "RawKind" false) (mem "RawWorker" true) (mem "isRaw32" false) (mem "sameRawKind" false) (mem "runtimeLTy" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "definedArityOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "installKnownFnMap" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "installKnownFnMap" ((PVar "e") (PVar "fns") (PVar "foreign")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "knownFnMap")) (EApp (EVar "Some") (EApp (EApp (EVar "omFromNames") (EVar "fns")) (EVar "foreign")))))
(DTypeSig true "installSigMap" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FnSig"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "FnSig")) (TyCon "Unit")))))
(DFunDef false "installSigMap" ((PVar "e") (PVar "t") (PVar "foreign")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sigMap")) (EApp (EVar "Some") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "t"))) (EVar "foreign")))))
(DTypeSig true "definedArity" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "definedArity" ((PVar "e") (PVar "hd")) (EApp (EApp (EApp (EVar "definedArityOf") (EFieldAccess (EVar "e") "arities")) (EVar "omEmpty")) (EVar "hd")))
(DTypeSig true "isKnownFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isKnownFn" ((PVar "e") (PVar "name")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "knownFnMap")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "m")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: knownFnMap read before install (internal error)"))))))
(DTypeSig true "canonFnName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonFnName" ((PVar "e") (PVar "name")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EVar "name") (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "mangled")) (EVar "mangled") (EVar "name"))))))
(DTypeSig true "sigLookup" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FnSig")))))
(DFunDef false "sigLookup" ((PVar "e") (PVar "name")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "sigMap")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "m"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: sigMap read before install (internal error)"))))))
(DTypeSig true "fnRetTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "fnRetTy" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" PWild (PVar "rty"))) () (EVar "rty")) (arm (PCon "None") () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))
(DTypeSig true "rawWorkerRet" (TyFun (TyCon "RawWorker") (TyCon "RawKind")))
(DFunDef false "rawWorkerRet" ((PCon "RawWorker" PWild PWild (PVar "r"))) (EVar "r"))
(DTypeSig true "rawWorkerCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker")))))))
(DFunDef false "rawWorkerCall" ((PVar "e") (PVar "f") (PVar "n")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "RawWorker" (PVar "ar") (PVar "ks") (PVar "r")) () (EIf (EBinOp "==" (EVar "ar") (EVar "n")) (EApp (EVar "Some") (ETuple (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LRawWorker") (EVar "name"))) (EApp (EApp (EApp (EVar "RawWorker") (EVar "ar")) (EVar "ks")) (EVar "r")))) (EVar "None")))))))))
(DTypeSig true "rawWorkerReturning" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "RawKind") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker"))))))))
(DFunDef false "rawWorkerReturning" ((PVar "e") (PVar "f") (PVar "n") (PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sym") (PVar "w")) () (EIf (EApp (EApp (EVar "sameRawKind") (EApp (EVar "rawWorkerRet") (EVar "w"))) (EVar "k")) (EApp (EVar "Some") (ETuple (EVar "sym") (EVar "w"))) (EVar "None")))))))
(DTypeSig true "rawWorkerReturning32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker")))))))
(DFunDef false "rawWorkerReturning32" ((PVar "e") (PVar "f") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sym") (PVar "w")) () (EIf (EApp (EVar "isRaw32") (EApp (EVar "rawWorkerRet") (EVar "w"))) (EApp (EVar "Some") (ETuple (EVar "sym") (EVar "w"))) (EVar "None")))))))
(DTypeSig true "tailWorker" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker") (TyApp (TyCon "List") (TyCon "CExpr")))))))))
(DFunDef false "tailWorker" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") (PVar "mode")) () (EIf (EBinOp "&&" (EApp (EVar "isExactCall") (EVar "mode")) (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "sym") (PVar "w"))) (ETuple (EVar "sym") (EVar "w") (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EApp (EVar "tailDefineRet") (EVar "self")))) (EVar "None"))) (arm PWild () (EVar "None"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isExactCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TailDefine" false) (mem "Emit" false) (mem "tailDefineRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false) (mem "FnSig" true) (mem "isLocal" false) (mem "RawKind" false) (mem "RawWorker" true) (mem "isRaw32" false) (mem "sameRawKind" false) (mem "runtimeLTy" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "definedArityOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "installKnownFnMap" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "installKnownFnMap" ((PVar "e") (PVar "fns") (PVar "foreign")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "knownFnMap")) (EApp (EVar "Some") (EApp (EApp (EVar "omFromNames") (EVar "fns")) (EVar "foreign")))))
(DTypeSig true "installSigMap" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FnSig"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "FnSig")) (TyCon "Unit")))))
(DFunDef false "installSigMap" ((PVar "e") (PVar "t") (PVar "foreign")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sigMap")) (EApp (EVar "Some") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "t"))) (EVar "foreign")))))
(DTypeSig true "definedArity" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "definedArity" ((PVar "e") (PVar "hd")) (EApp (EApp (EApp (EVar "definedArityOf") (EFieldAccess (EVar "e") "arities")) (EVar "omEmpty")) (EVar "hd")))
(DTypeSig true "isKnownFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isKnownFn" ((PVar "e") (PVar "name")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "knownFnMap")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "m")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: knownFnMap read before install (internal error)"))))))
(DTypeSig true "canonFnName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonFnName" ((PVar "e") (PVar "name")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EVar "name") (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "mangled")) (EVar "mangled") (EVar "name"))))))
(DTypeSig true "sigLookup" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FnSig")))))
(DFunDef false "sigLookup" ((PVar "e") (PVar "name")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "sigMap")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "m"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: sigMap read before install (internal error)"))))))
(DTypeSig true "fnRetTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "fnRetTy" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PCon "FnSig" PWild (PVar "rty"))) () (EVar "rty")) (arm (PCon "None") () (EApp (EVar "runtimeLTy") (EVar "RTValue")))))
(DTypeSig true "rawWorkerRet" (TyFun (TyCon "RawWorker") (TyCon "RawKind")))
(DFunDef false "rawWorkerRet" ((PCon "RawWorker" PWild PWild (PVar "r"))) (EVar "r"))
(DTypeSig true "rawWorkerCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker")))))))
(DFunDef false "rawWorkerCall" ((PVar "e") (PVar "f") (PVar "n")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "RawWorker" (PVar "ar") (PVar "ks") (PVar "r")) () (EIf (EBinOp "==" (EVar "ar") (EVar "n")) (EApp (EVar "Some") (ETuple (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LRawWorker") (EVar "name"))) (EApp (EApp (EApp (EVar "RawWorker") (EVar "ar")) (EVar "ks")) (EVar "r")))) (EVar "None")))))))))
(DTypeSig true "rawWorkerReturning" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "RawKind") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker"))))))))
(DFunDef false "rawWorkerReturning" ((PVar "e") (PVar "f") (PVar "n") (PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sym") (PVar "w")) () (EIf (EApp (EApp (EVar "sameRawKind") (EApp (EVar "rawWorkerRet") (EVar "w"))) (EVar "k")) (EApp (EVar "Some") (ETuple (EVar "sym") (EVar "w"))) (EVar "None")))))))
(DTypeSig true "rawWorkerReturning32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker")))))))
(DFunDef false "rawWorkerReturning32" ((PVar "e") (PVar "f") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "f")) (EVar "n"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sym") (PVar "w")) () (EIf (EApp (EVar "isRaw32") (EApp (EVar "rawWorkerRet") (EVar "w"))) (EApp (EVar "Some") (ETuple (EVar "sym") (EVar "w"))) (EVar "None")))))))
(DTypeSig true "tailWorker" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "RawWorker") (TyApp (TyCon "List") (TyCon "CExpr")))))))))
(DFunDef false "tailWorker" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args") (PVar "mode")) () (EIf (EBinOp "&&" (EApp (EVar "isExactCall") (EVar "mode")) (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "sym") (PVar "w"))) (ETuple (EVar "sym") (EVar "w") (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EApp (EVar "tailDefineRet") (EVar "self")))) (EVar "None"))) (arm PWild () (EVar "None"))))
