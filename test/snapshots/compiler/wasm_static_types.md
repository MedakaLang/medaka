# META
source_lines=329
stages=DESUGAR,MARK
# SOURCE
-- The static type of a binder, a call and an expression, read from the stamps Core
-- carries, and the instruction the types of a binary operator select.

import frontend.ast.{isTaggedFixedHead}
import ir.core_ir.{
  CProgram(..), CBind(..), CExpr(..), CStmt(..), CArm(..), CallSite(..),
  CallMode(..), litRuntimeType
}
import ir.extern_types.{ExternDeclFact(..)}
import ir.extern_lower.{externRuntimeKey}
import backend.trmc_analysis.{bindName}
import types.runtime_types.{BinderRow(..), RuntimeType(..), binderOrdinal}
import support.ordmap.{
  OrdMap, omEmpty, omLookup, omHasKey, omFromNames, omFromPairs
}
import support.util.{reverseL, filterList, contains}
import backend.wasm_core_shapes.{appHead, isValBind}
import backend.wasm_scope.{
  Env, EnvRef(..), envBindGroups, envBindPat, envHas, envLookup
}

public export data WasmTypeContext = WasmTypeContext {
  rows : OrdMap BinderRow,
  tops : OrdMap BinderRow,
  fnNames : OrdMap Unit,
  valNames : OrdMap Unit,
  externFacts : OrdMap ExternDeclFact,
  ctorFloatFields : OrdMap (List Int),
  ctorArities : List (String, Int),
}

export
wasmTypeContext : OrdMap (List Int) -> CProgram -> WasmTypeContext
wasmTypeContext ctorFields (CProgram groups ctorArs _ _ _ facts) =
  let rows =
    omFromPairs
      (reverseL
        (map
          (row => (intToString (binderOrdinal row.brId), row))
          facts.factBinders))
      omEmpty
  WasmTypeContext {
    rows = rows,
    tops =
      omFromPairs
        (reverseL
          (filterMap
            ((CBind n _ _ bid) =>
              map
                (row => (n, row))
                (omLookup (intToString (binderOrdinal bid)) rows))
            groups))
        omEmpty,
    fnNames =
      omFromNames
        (map
          bindName
          (filterList (b => bindName b /= "main" && not (isValBind b)) groups))
        omEmpty,
    valNames =
      omFromNames
        (map
          bindName
          (filterList (b => bindName b /= "main" && isValBind b) groups))
        omEmpty,
    externFacts = facts.factExterns,
    ctorFloatFields = ctorFields,
    ctorArities = ctorArs,
  }

runtimeKeyD : WasmTypeContext -> String -> String
runtimeKeyD ctx symbol = optionOr "" (externRuntimeKey ctx.externFacts symbol)

stampRowOf : WasmTypeContext -> String -> Option BinderRow
stampRowOf prog ord = omLookup ord prog.rows

-- the stamp row of the binder a reference to [x] reaches: its local binder when
-- [x] is bound in [env], else the top-level binding of that name
varRow : WasmTypeContext -> Env -> String -> Option BinderRow
varRow prog env x = match envLookup x env
  LocalBinder ord | LocalFunction ord _ _ => stampRowOf prog ord
  LocalUnstamped => None
  LocalSynthetic _ => None
  NotLocal => omLookup x prog.tops

-- what a reference to [x] holds; RTValue where no row states it
export
varStamp : WasmTypeContext -> Env -> String -> RuntimeType
varStamp prog env x = match varRow prog env x
  Some row => row.brType
  None => RTValue

-- what a call to [fn] returns once saturated: its return stamp, or for a runtime
-- extern (a name no binder in the program has) the result type its declaration in
-- `stdlib/runtime.mdk` gives
export
returnStamp : WasmTypeContext -> Env -> String -> RuntimeType
returnStamp prog env fn = match varRow prog env fn
  Some row => optionOr RTValue row.brReturns
  None =>
    if envHas fn env
      || omHasKey fn prog.fnNames
      || omHasKey fn prog.valNames then
      RTValue
    else
      externResultStamp (runtimeKeyD prog fn)

-- The result type of the runtime extern [fn], for the externs whose result
-- decides how a value is printed or computed on.  RTValue where it is none of
-- them.
externResultStamp : String -> RuntimeType
externResultStamp fn =
  if contains fn [
    "intToString",
    "charToStr",
    "stringConcat",
    "stringSlice",
    "stringSliceBytes",
    "stringToUpper",
    "stringToLower",
    "floatToString",
    "stringFromChars",
    "stringFromUtf8Bytes",
  ] then
    RTString
  else if contains fn [
    "randomBool",
    "charIsAlpha",
    "charIsSpace",
    "charIsUpper",
    "charIsLower",
    "charIsPunct",
  ] then
    RTBool
  else if contains fn ["randomChar", "charToUpper", "charToLower"] then
    RTChar
  else if contains fn ["intToFloat", "randomFloat"] then
    RTFloat
  else if contains fn [
    "putStr", "putStrLn", "ePutStr", "ePutStrLn", "flushStdout"
  ] then
    RTUnit
  else
    RTValue

-- The static type of [e], read off stamped Core without emitting it: a literal
-- states its own type, a variable its binder's stamp, an operator node its
-- stamped scalar tag (or its operands'), and a saturated call its callee's
-- return stamp.  RTValue where nothing states it.
export
cexprStamp : WasmTypeContext -> Env -> CExpr -> RuntimeType
cexprStamp _ _ (CLit l) = litRuntimeType l
cexprStamp _ _ (CVar "True" _) = RTBool
cexprStamp _ _ (CVar "False" _) = RTBool
cexprStamp prog env (CVar x _) =
  if runtimeKeyD prog x == "pi" || runtimeKeyD prog x == "e" then
    RTFloat
  else
    varStamp prog env x
cexprStamp prog env (CBinPrim op l r tag _) =
  if isCmpOp op then
    RTBool
  else if op == "::" then
    RTCon
  else if isArithOp op then
    arithStamp prog env tag l r
  else
    appendStamp (cexprStamp prog env l) (cexprStamp prog env r)
cexprStamp prog env (CUnOp "-" x tag _) = negationStamp prog env tag x
cexprStamp prog env (CIf _ t f) =
  stampOrElse (cexprStamp prog env t) (cexprStamp prog env f)
cexprStamp prog env (CLet _ pat _ b) = cexprStamp prog (envBindPat pat env) b
cexprStamp prog env (CLetGroup binds b) =
  cexprStamp prog (envBindGroups binds env) b
cexprStamp prog env (CBlock stmts) = blockStamp prog env stmts
cexprStamp prog env (CStatic e) = cexprStamp prog env e
cexprStamp prog env (CDecision _ arms _) = armsStamp prog env arms
cexprStamp prog env (CMatch _ arms) = armsStamp prog env arms
cexprStamp prog env (app@(CApp _ _ (CallSite mode _ _))) = match mode
  CallPartial _ => RTValue
  CallOver _ => RTValue
  _ => match appHead app
    CVar fn _ => returnStamp prog env fn
    CDict fn _ => returnStamp prog env fn
    _ => RTValue
cexprStamp prog _ (CFieldAccess _ _ recName ord) =
  if ord >= 0
    && any (== ord) (optionOr [] (omLookup recName prog.ctorFloatFields)) then
    RTFloat
  else
    RTValue
-- These nodes state no scalar type.
cexprStamp _ _ (CUnOp _ _ _ _ | CLam _ _ | CTuple _ | CList _ | CArray _ | CRecord _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  RTValue

-- `++` appends two Strings or two Lists.  Where neither operand states which,
-- the result prints as a String: a List-valued `main` has no print.
appendStamp : RuntimeType -> RuntimeType -> RuntimeType
appendStamp RTValue RTValue = RTString
appendStamp a RTValue = a
appendStamp _ b = b

-- A negation's result: the typechecker's scalar tag where it states one, else the
-- operand's.
export
negationStamp : WasmTypeContext -> Env -> String -> CExpr -> RuntimeType
negationStamp prog env tag x
  | tag == "Float" = RTFloat
  | tag == "Int" = RTInt
  | otherwise = cexprStamp prog env x

-- the arithmetic result of two operands: the typechecker's scalar tag where it
-- states one, else a Float operand makes a Float result
arithStamp : WasmTypeContext -> Env -> String -> CExpr -> CExpr -> RuntimeType
arithStamp prog env tag l r =
  if tag == "Float" then
    RTFloat
  else if tag == "U64" then
    RTU64
  else if tag == "I64" then
    RTI64
  else if isTaggedFixedHead tag then
    RTInt
  else
    stampOrElse (cexprStamp prog env l) (cexprStamp prog env r)

-- [a] where it states a type, else [b]
stampOrElse : RuntimeType -> RuntimeType -> RuntimeType
stampOrElse RTValue b = b
stampOrElse a _ = a

blockStamp : WasmTypeContext -> Env -> List CStmt -> RuntimeType
blockStamp _ _ [] = RTValue
blockStamp prog env [CSExpr e] = cexprStamp prog env e
blockStamp prog env ((CSLet _ pat _) :: rest) =
  blockStamp prog (envBindPat pat env) rest
blockStamp prog env (_ :: rest) = blockStamp prog env rest

armsStamp : WasmTypeContext -> Env -> List CArm -> RuntimeType
armsStamp prog env xs0 = go xs0
  where
    go [] = RTValue
    go ((CArm pat _ body) :: rest) =
      stampOrElse (cexprStamp prog (envBindPat pat env) body) (go rest)
    go ((CArmAlt _ _ _) :: rest) = go rest

isPolyNumBinop : WasmTypeContext -> Env -> CExpr -> CExpr -> Bool
isPolyNumBinop prog env l r =
  isPolyNumOperand prog env l || isPolyNumOperand prog env r

isPolyNumOperand : WasmTypeContext -> Env -> CExpr -> Bool
isPolyNumOperand prog env (CVar x _) = match varRow prog env x
  Some row => row.brType == RTValue
  None => False
isPolyNumOperand _ _ _ = False

isArithOp : String -> Bool
isArithOp op = contains op ["+", "-", "*", "/", "%"]

export
isCmpOp : String -> Bool
isCmpOp op = contains op ["==", "/=", "<", ">", "<=", ">="]

-- How a binary operator computes, which its tag and its operands' types decide.
public export data WasmBin =
  -- over raw i64s, an `Int` or another type whose order and equality are its word's
  | BinInt
  -- as `BinInt`, and brought back into the range of its fixed width
  | BinFixed
  | BinU64
  | BinI64
  | BinFloat
  -- a comparison of two strings
  | BinString
  -- a comparison the runtime makes by the shape of the left operand
  | BinValueCmp
  -- the same in a program that has no strings: the operands are numbers
  | BinNumberCmp
  -- arithmetic the runtime does by the shape of the left operand
  | BinValueArith
  deriving (Eq)

-- [str] is whether the program has strings.
export
selectWasmBin : WasmTypeContext ->
  Bool ->
  Env ->
  String ->
  CExpr ->
  CExpr ->
  String ->
  WasmBin
selectWasmBin ctx str env op l r tag
  | not cmp && not arith = BinInt
  | arith && isTaggedFixedHead tag = BinFixed
  | tag == "U64" = BinU64
  | tag == "I64" = BinI64
  -- the stamp decides, whatever the operands' own binders say
  | tag == "Int" || cmp && isWordTag tag = BinInt
  | cmp && tag == "String" = BinString
  | tag == "Float"
    || cexprStamp ctx env l == RTFloat
    || cexprStamp ctx env r == RTFloat = BinFloat
  | cmp && str = BinValueCmp
  | isPolyNumBinop ctx env l r = if cmp then BinNumberCmp else BinValueArith
  | otherwise = BinInt
  where
    cmp = isCmpOp op
    arith = isArithOp op

-- A comparison stamped with one of these reads both operands as machine integers:
-- an `Int`-shaped value whose order and equality are its word's.
isWordTag : String -> Bool
isWordTag tag = tag == "Char" || tag == "Bool" || isTaggedFixedHead tag

-- collect the 0-based indices of "Float" fields from a type-head list.
floatFieldIndices : List String -> Int -> List Int
floatFieldIndices [] _ = []
floatFieldIndices ("Float" :: rest) i = i :: floatFieldIndices rest (i + 1)
floatFieldIndices (_ :: rest) i = floatFieldIndices rest (i + 1)

-- the positions of each constructor's `Float` fields, from its fields' type heads
export
ctorFloatFieldIndex : List (String, List String) -> OrdMap (List Int)
ctorFloatFieldIndex fields =
  omFromPairs
    (reverseL
      (map ((ctor, typeNames) => (ctor, floatFieldIndices typeNames 0)) fields))
    omEmpty
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CExpr" true) (mem "CStmt" true) (mem "CArm" true) (mem "CallSite" true) (mem "CallMode" true) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "appHead" false) (mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "EnvRef" true) (mem "envBindGroups" false) (mem "envBindPat" false) (mem "envHas" false) (mem "envLookup" false))))
(DData Public "WasmTypeContext" () ((variant "WasmTypeContext" (ConNamed (field "rows" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "tops" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "fnNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "valNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "ctorArities" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DTypeSig true "wasmTypeContext" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyCon "WasmTypeContext"))))
(DFunDef false "wasmTypeContext" ((PVar "ctorFields") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (EVar "row")))) (EFieldAccess (EVar "facts") "factBinders")))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "WasmTypeContext" ((fa "rows" (EVar "rows")) (fa "tops" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "filterMap") (ELam ((PCon "CBind" (PVar "n") PWild PWild (PVar "bid"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EVar "n") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "rows"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "fnNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b")))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "valNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "isValBind") (EVar "b"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "externFacts" (EFieldAccess (EVar "facts") "factExterns")) (fa "ctorFloatFields" (EVar "ctorFields")) (fa "ctorArities" (EVar "ctorArs")))))))
(DTypeSig false "runtimeKeyD" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeKeyD" ((PVar "ctx") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol"))))
(DTypeSig false "stampRowOf" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow")))))
(DFunDef false "stampRowOf" ((PVar "prog") (PVar "ord")) (EApp (EApp (EVar "omLookup") (EVar "ord")) (EFieldAccess (EVar "prog") "rows")))
(DTypeSig false "varRow" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow"))))))
(DFunDef false "varRow" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "x")) (EVar "env")) (arm (POr (PCon "LocalBinder" (PVar "ord")) (PCon "LocalFunction" (PVar "ord") PWild PWild)) () (EApp (EApp (EVar "stampRowOf") (EVar "prog")) (EVar "ord"))) (arm (PCon "LocalUnstamped") () (EVar "None")) (arm (PCon "LocalSynthetic" PWild) () (EVar "None")) (arm (PCon "NotLocal") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "prog") "tops")))))
(DTypeSig true "varStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "varStamp" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "brType")) (arm (PCon "None") () (EVar "RTValue"))))
(DTypeSig true "returnStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "returnStamp" ((PVar "prog") (PVar "env") (PVar "fn")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "fn")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EFieldAccess (EVar "row") "brReturns"))) (arm (PCon "None") () (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "envHas") (EVar "fn")) (EVar "env")) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "fnNames"))) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "valNames"))) (EVar "RTValue") (EApp (EVar "externResultStamp") (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "fn")))))))
(DTypeSig false "externResultStamp" (TyFun (TyCon "String") (TyCon "RuntimeType")))
(DFunDef false "externResultStamp" ((PVar "fn")) (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToString")) (ELit (LString "charToStr")) (ELit (LString "stringConcat")) (ELit (LString "stringSlice")) (ELit (LString "stringSliceBytes")) (ELit (LString "stringToUpper")) (ELit (LString "stringToLower")) (ELit (LString "floatToString")) (ELit (LString "stringFromChars")) (ELit (LString "stringFromUtf8Bytes")))) (EVar "RTString") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomBool")) (ELit (LString "charIsAlpha")) (ELit (LString "charIsSpace")) (ELit (LString "charIsUpper")) (ELit (LString "charIsLower")) (ELit (LString "charIsPunct")))) (EVar "RTBool") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomChar")) (ELit (LString "charToUpper")) (ELit (LString "charToLower")))) (EVar "RTChar") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToFloat")) (ELit (LString "randomFloat")))) (EVar "RTFloat") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "putStr")) (ELit (LString "putStrLn")) (ELit (LString "ePutStr")) (ELit (LString "ePutStrLn")) (ELit (LString "flushStdout")))) (EVar "RTUnit") (EVar "RTValue")))))))
(DTypeSig true "cexprStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litRuntimeType") (EVar "l")))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "True")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "False")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "pi"))) (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "e")))) (EVar "RTFloat") (EApp (EApp (EApp (EVar "varStamp") (EVar "prog")) (EVar "env")) (EVar "x"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EVar "RTBool") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "RTCon") (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "arithStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "appendStamp") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r")))))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EApp (EApp (EApp (EApp (EVar "negationStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "x")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "t"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "f"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLet" PWild (PVar "pat") PWild (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "stmts")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (EVar "mode") (arm (PCon "CallPartial" PWild) () (EVar "RTValue")) (arm (PCon "CallOver" PWild) () (EVar "RTValue")) (arm PWild () (EMatch (EApp (EVar "appHead") (EVar "app")) (arm (PCon "CVar" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm (PCon "CDict" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm PWild () (EVar "RTValue"))))))
(DFunDef false "cexprStamp" ((PVar "prog") PWild (PCon "CFieldAccess" PWild PWild (PVar "recName") (PVar "ord"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "ord") (ELit (LInt 0))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "ord")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "recName")) (EFieldAccess (EVar "prog") "ctorFloatFields"))))) (EVar "RTFloat") (EVar "RTValue")))
(DFunDef false "cexprStamp" (PWild PWild (POr (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "RTValue"))
(DTypeSig false "appendStamp" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "appendStamp" ((PCon "RTValue") (PCon "RTValue")) (EVar "RTString"))
(DFunDef false "appendStamp" ((PVar "a") (PCon "RTValue")) (EVar "a"))
(DFunDef false "appendStamp" (PWild (PVar "b")) (EVar "b"))
(DTypeSig true "negationStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "RuntimeType"))))))
(DFunDef false "negationStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "x")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EVar "RTInt") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arithStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))))
(DFunDef false "arithStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "l") (PVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U64"))) (EVar "RTU64") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I64"))) (EVar "RTI64") (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (EVar "RTInt") (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r"))))))))
(DTypeSig false "stampOrElse" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "stampOrElse" ((PCon "RTValue") (PVar "b")) (EVar "b"))
(DFunDef false "stampOrElse" ((PVar "a") PWild) (EVar "a"))
(DTypeSig false "blockStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "RuntimeType")))))
(DFunDef false "blockStamp" (PWild PWild (PList)) (EVar "RTValue"))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "rest")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "rest")))
(DTypeSig false "armsStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "RuntimeType")))))
(DFunDef false "armsStamp" ((PVar "prog") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "RTValue")) (clause ((PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "isPolyNumBinop" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isPolyNumBinop" ((PVar "prog") (PVar "env") (PVar "l") (PVar "r")) (EBinOp "||" (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "l")) (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "r"))))
(DTypeSig false "isPolyNumOperand" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isPolyNumOperand" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTValue"))) (arm (PCon "None") () (EVar "False"))))
(DFunDef false "isPolyNumOperand" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "isArithOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isArithOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%")))))
(DTypeSig true "isCmpOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCmpOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")))))
(DData Public "WasmBin" () ((variant "BinInt" (ConPos)) (variant "BinFixed" (ConPos)) (variant "BinU64" (ConPos)) (variant "BinI64" (ConPos)) (variant "BinFloat" (ConPos)) (variant "BinString" (ConPos)) (variant "BinValueCmp" (ConPos)) (variant "BinNumberCmp" (ConPos)) (variant "BinValueArith" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WasmBin")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BinInt") (PCon "BinInt")) () (EVar "True")) (arm (PTuple (PCon "BinFixed") (PCon "BinFixed")) () (EVar "True")) (arm (PTuple (PCon "BinU64") (PCon "BinU64")) () (EVar "True")) (arm (PTuple (PCon "BinI64") (PCon "BinI64")) () (EVar "True")) (arm (PTuple (PCon "BinFloat") (PCon "BinFloat")) () (EVar "True")) (arm (PTuple (PCon "BinString") (PCon "BinString")) () (EVar "True")) (arm (PTuple (PCon "BinValueCmp") (PCon "BinValueCmp")) () (EVar "True")) (arm (PTuple (PCon "BinNumberCmp") (PCon "BinNumberCmp")) () (EVar "True")) (arm (PTuple (PCon "BinValueArith") (PCon "BinValueArith")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "selectWasmBin" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Bool") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "WasmBin")))))))))
(DFunDef false "selectWasmBin" ((PVar "ctx") (PVar "str") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (ELetGroup ((lgb "cmp" (clause () (EApp (EVar "isCmpOp") (EVar "op")))) (lgb "arith" (clause () (EApp (EVar "isArithOp") (EVar "op"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "cmp")) (EApp (EVar "not") (EVar "arith"))) (EVar "BinInt") (EIf (EBinOp "&&" (EVar "arith") (EApp (EVar "isTaggedFixedHead") (EVar "tag"))) (EVar "BinFixed") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U64"))) (EVar "BinU64") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I64"))) (EVar "BinI64") (EIf (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EBinOp "&&" (EVar "cmp") (EApp (EVar "isWordTag") (EVar "tag")))) (EVar "BinInt") (EIf (EBinOp "&&" (EVar "cmp") (EBinOp "==" (EVar "tag") (ELit (LString "String")))) (EVar "BinString") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "RTFloat"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "r")) (EVar "RTFloat"))) (EVar "BinFloat") (EIf (EBinOp "&&" (EVar "cmp") (EVar "str")) (EVar "BinValueCmp") (EIf (EApp (EApp (EApp (EApp (EVar "isPolyNumBinop") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "r")) (EIf (EVar "cmp") (EVar "BinNumberCmp") (EVar "BinValueArith")) (EIf (EVar "otherwise") (EVar "BinInt") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))))
(DTypeSig false "isWordTag" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWordTag" ((PVar "tag")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Char"))) (EBinOp "==" (EVar "tag") (ELit (LString "Bool")))) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))))
(DTypeSig false "floatFieldIndices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "floatFieldIndices" ((PList) PWild) (EListLit))
(DFunDef false "floatFieldIndices" ((PCons (PLit (LString "Float")) (PVar "rest")) (PVar "i")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "floatFieldIndices" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig true "ctorFloatFieldIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ctorFloatFieldIndex" ((PVar "fields")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "ctor") (PVar "typeNames"))) (ETuple (EVar "ctor") (EApp (EApp (EVar "floatFieldIndices") (EVar "typeNames")) (ELit (LInt 0)))))) (EVar "fields")))) (EVar "omEmpty")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CExpr" true) (mem "CStmt" true) (mem "CArm" true) (mem "CallSite" true) (mem "CallMode" true) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "appHead" false) (mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "EnvRef" true) (mem "envBindGroups" false) (mem "envBindPat" false) (mem "envHas" false) (mem "envLookup" false))))
(DData Public "WasmTypeContext" () ((variant "WasmTypeContext" (ConNamed (field "rows" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "tops" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "fnNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "valNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "ctorArities" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DTypeSig true "wasmTypeContext" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyCon "WasmTypeContext"))))
(DFunDef false "wasmTypeContext" ((PVar "ctorFields") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (EVar "row")))) (EFieldAccess (EVar "facts") "factBinders")))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "WasmTypeContext" ((fa "rows" (EVar "rows")) (fa "tops" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "CBind" (PVar "n") PWild PWild (PVar "bid"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EVar "n") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "rows"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "fnNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b")))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "valNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "isValBind") (EVar "b"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "externFacts" (EFieldAccess (EVar "facts") "factExterns")) (fa "ctorFloatFields" (EVar "ctorFields")) (fa "ctorArities" (EVar "ctorArs")))))))
(DTypeSig false "runtimeKeyD" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeKeyD" ((PVar "ctx") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol"))))
(DTypeSig false "stampRowOf" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow")))))
(DFunDef false "stampRowOf" ((PVar "prog") (PVar "ord")) (EApp (EApp (EVar "omLookup") (EVar "ord")) (EFieldAccess (EVar "prog") "rows")))
(DTypeSig false "varRow" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow"))))))
(DFunDef false "varRow" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "x")) (EVar "env")) (arm (POr (PCon "LocalBinder" (PVar "ord")) (PCon "LocalFunction" (PVar "ord") PWild PWild)) () (EApp (EApp (EVar "stampRowOf") (EVar "prog")) (EVar "ord"))) (arm (PCon "LocalUnstamped") () (EVar "None")) (arm (PCon "LocalSynthetic" PWild) () (EVar "None")) (arm (PCon "NotLocal") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "prog") "tops")))))
(DTypeSig true "varStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "varStamp" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "brType")) (arm (PCon "None") () (EVar "RTValue"))))
(DTypeSig true "returnStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "returnStamp" ((PVar "prog") (PVar "env") (PVar "fn")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "fn")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EFieldAccess (EVar "row") "brReturns"))) (arm (PCon "None") () (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "envHas") (EVar "fn")) (EVar "env")) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "fnNames"))) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "valNames"))) (EVar "RTValue") (EApp (EVar "externResultStamp") (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "fn")))))))
(DTypeSig false "externResultStamp" (TyFun (TyCon "String") (TyCon "RuntimeType")))
(DFunDef false "externResultStamp" ((PVar "fn")) (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToString")) (ELit (LString "charToStr")) (ELit (LString "stringConcat")) (ELit (LString "stringSlice")) (ELit (LString "stringSliceBytes")) (ELit (LString "stringToUpper")) (ELit (LString "stringToLower")) (ELit (LString "floatToString")) (ELit (LString "stringFromChars")) (ELit (LString "stringFromUtf8Bytes")))) (EVar "RTString") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomBool")) (ELit (LString "charIsAlpha")) (ELit (LString "charIsSpace")) (ELit (LString "charIsUpper")) (ELit (LString "charIsLower")) (ELit (LString "charIsPunct")))) (EVar "RTBool") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomChar")) (ELit (LString "charToUpper")) (ELit (LString "charToLower")))) (EVar "RTChar") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToFloat")) (ELit (LString "randomFloat")))) (EVar "RTFloat") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "putStr")) (ELit (LString "putStrLn")) (ELit (LString "ePutStr")) (ELit (LString "ePutStrLn")) (ELit (LString "flushStdout")))) (EVar "RTUnit") (EVar "RTValue")))))))
(DTypeSig true "cexprStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litRuntimeType") (EVar "l")))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "True")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "False")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "pi"))) (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "e")))) (EVar "RTFloat") (EApp (EApp (EApp (EVar "varStamp") (EVar "prog")) (EVar "env")) (EVar "x"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EVar "RTBool") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "RTCon") (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "arithStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "appendStamp") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r")))))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EApp (EApp (EApp (EApp (EVar "negationStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "x")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "t"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "f"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLet" PWild (PVar "pat") PWild (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "stmts")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (EVar "mode") (arm (PCon "CallPartial" PWild) () (EVar "RTValue")) (arm (PCon "CallOver" PWild) () (EVar "RTValue")) (arm PWild () (EMatch (EApp (EVar "appHead") (EVar "app")) (arm (PCon "CVar" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm (PCon "CDict" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm PWild () (EVar "RTValue"))))))
(DFunDef false "cexprStamp" ((PVar "prog") PWild (PCon "CFieldAccess" PWild PWild (PVar "recName") (PVar "ord"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "ord") (ELit (LInt 0))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "ord")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "recName")) (EFieldAccess (EVar "prog") "ctorFloatFields"))))) (EVar "RTFloat") (EVar "RTValue")))
(DFunDef false "cexprStamp" (PWild PWild (POr (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "RTValue"))
(DTypeSig false "appendStamp" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "appendStamp" ((PCon "RTValue") (PCon "RTValue")) (EVar "RTString"))
(DFunDef false "appendStamp" ((PVar "a") (PCon "RTValue")) (EVar "a"))
(DFunDef false "appendStamp" (PWild (PVar "b")) (EVar "b"))
(DTypeSig true "negationStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "RuntimeType"))))))
(DFunDef false "negationStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "x")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EVar "RTInt") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arithStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))))
(DFunDef false "arithStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "l") (PVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U64"))) (EVar "RTU64") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I64"))) (EVar "RTI64") (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (EVar "RTInt") (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r"))))))))
(DTypeSig false "stampOrElse" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "stampOrElse" ((PCon "RTValue") (PVar "b")) (EVar "b"))
(DFunDef false "stampOrElse" ((PVar "a") PWild) (EVar "a"))
(DTypeSig false "blockStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "RuntimeType")))))
(DFunDef false "blockStamp" (PWild PWild (PList)) (EVar "RTValue"))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "rest")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "rest")))
(DTypeSig false "armsStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "RuntimeType")))))
(DFunDef false "armsStamp" ((PVar "prog") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "RTValue")) (clause ((PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "isPolyNumBinop" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isPolyNumBinop" ((PVar "prog") (PVar "env") (PVar "l") (PVar "r")) (EBinOp "||" (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "l")) (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "r"))))
(DTypeSig false "isPolyNumOperand" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isPolyNumOperand" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTValue"))) (arm (PCon "None") () (EVar "False"))))
(DFunDef false "isPolyNumOperand" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "isArithOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isArithOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%")))))
(DTypeSig true "isCmpOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCmpOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")))))
(DData Public "WasmBin" () ((variant "BinInt" (ConPos)) (variant "BinFixed" (ConPos)) (variant "BinU64" (ConPos)) (variant "BinI64" (ConPos)) (variant "BinFloat" (ConPos)) (variant "BinString" (ConPos)) (variant "BinValueCmp" (ConPos)) (variant "BinNumberCmp" (ConPos)) (variant "BinValueArith" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WasmBin")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BinInt") (PCon "BinInt")) () (EVar "True")) (arm (PTuple (PCon "BinFixed") (PCon "BinFixed")) () (EVar "True")) (arm (PTuple (PCon "BinU64") (PCon "BinU64")) () (EVar "True")) (arm (PTuple (PCon "BinI64") (PCon "BinI64")) () (EVar "True")) (arm (PTuple (PCon "BinFloat") (PCon "BinFloat")) () (EVar "True")) (arm (PTuple (PCon "BinString") (PCon "BinString")) () (EVar "True")) (arm (PTuple (PCon "BinValueCmp") (PCon "BinValueCmp")) () (EVar "True")) (arm (PTuple (PCon "BinNumberCmp") (PCon "BinNumberCmp")) () (EVar "True")) (arm (PTuple (PCon "BinValueArith") (PCon "BinValueArith")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "selectWasmBin" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Bool") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "WasmBin")))))))))
(DFunDef false "selectWasmBin" ((PVar "ctx") (PVar "str") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (ELetGroup ((lgb "cmp" (clause () (EApp (EVar "isCmpOp") (EVar "op")))) (lgb "arith" (clause () (EApp (EVar "isArithOp") (EVar "op"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "cmp")) (EApp (EVar "not") (EVar "arith"))) (EVar "BinInt") (EIf (EBinOp "&&" (EVar "arith") (EApp (EVar "isTaggedFixedHead") (EVar "tag"))) (EVar "BinFixed") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U64"))) (EVar "BinU64") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I64"))) (EVar "BinI64") (EIf (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EBinOp "&&" (EVar "cmp") (EApp (EVar "isWordTag") (EVar "tag")))) (EVar "BinInt") (EIf (EBinOp "&&" (EVar "cmp") (EBinOp "==" (EVar "tag") (ELit (LString "String")))) (EVar "BinString") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "RTFloat"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "r")) (EVar "RTFloat"))) (EVar "BinFloat") (EIf (EBinOp "&&" (EVar "cmp") (EVar "str")) (EVar "BinValueCmp") (EIf (EApp (EApp (EApp (EApp (EVar "isPolyNumBinop") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "r")) (EIf (EVar "cmp") (EVar "BinNumberCmp") (EVar "BinValueArith")) (EIf (EVar "otherwise") (EVar "BinInt") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))))
(DTypeSig false "isWordTag" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWordTag" ((PVar "tag")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Char"))) (EBinOp "==" (EVar "tag") (ELit (LString "Bool")))) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))))
(DTypeSig false "floatFieldIndices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "floatFieldIndices" ((PList) PWild) (EListLit))
(DFunDef false "floatFieldIndices" ((PCons (PLit (LString "Float")) (PVar "rest")) (PVar "i")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "floatFieldIndices" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig true "ctorFloatFieldIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ctorFloatFieldIndex" ((PVar "fields")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "ctor") (PVar "typeNames"))) (ETuple (EVar "ctor") (EApp (EApp (EVar "floatFieldIndices") (EVar "typeNames")) (ELit (LInt 0)))))) (EVar "fields")))) (EVar "omEmpty")))
