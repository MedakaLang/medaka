# META
source_lines=180
stages=DESUGAR,MARK
# SOURCE
-- What a program's `main` prints: whether its value is a Unit, and the call that
-- prints any other scalar.

import backend.wasm_repr.{WasmRepr(..)}
import backend.wasm_demand.{appHead, envEmpty}
import ir.core_walk.{patBinders}
import ir.core_ir.{CArm(..), CBind(..), CClause(..), CExpr(..), CStmt(..)}
import types.runtime_types.{RuntimeType(..)}
import support.ordmap.{OrdMap, omDelete, omEmpty, omFromPairs, omLookup}
import support.util.{contains}
import backend.wasm_emit_prog.{Prog(..), cexprStamp, returnStamp, varStamp}
import backend.wasm_emit_gaps.{gapLP, missLP}
import backend.wasm_emit_calls.{rtCallW, unboxIntW}
import backend.wasm_emit_externs.{runtimeNameW}

public export data WTy = WInt | WBool | WUnit | WStr | WRef | WChar | WFloat

export
printFor : Prog -> WTy -> List String
-- `$mdk_print_bool` takes an i32
printFor prog WInt = ["    " ++ rtCallW prog "mdk_print_int" 1]
printFor prog WBool =
  ["    i32.wrap_i64", "    " ++ rtCallW prog "mdk_print_bool" 1]
printFor prog WUnit =
  gapLP prog "scalar-mode: Unit main has no scalar value to print"
printFor prog WStr =
  missLP
    prog
    "scalar-mode main produced a String — internal mode mismatch (strings force ref-mode)"
printFor prog WChar =
  missLP
    prog
    "scalar-mode main produced a Char — internal mode mismatch (Char main forces ref-mode)"
printFor prog WRef =
  missLP prog "scalar-mode main produced a (ref eq) — internal mode mismatch"
printFor prog WFloat =
  missLP
    prog
    "scalar-mode main produced a Float — internal mode mismatch (Float forces ref-mode)"

export
rawPrintKindW : WasmRepr -> WTy
rawPrintKindW WBool64 = WBool
rawPrintKindW WUnit64 = WUnit
rawPrintKindW _ = WInt

-- Whether `main` answers Unit, so that nothing is printed for it: by the return stamp of
-- the function it applies, or by following a top-level value without parameters ([cafs])
-- to its body.  A value followed is dropped from the map, so a cycle ends at False.
export
mainBodyIsUnit : Prog -> OrdMap CExpr -> CExpr -> Bool
mainBodyIsUnit prog _ (CApp f _ _) = match appHead f
  CVar fn _ =>
    isUnitExtern (runtimeNameW prog fn)
      || returnStamp prog envEmpty fn == RTUnit
  CDict fn _ => returnStamp prog envEmpty fn == RTUnit
  _ => False
mainBodyIsUnit prog cafs (CVar fn _) =
  if returnStamp prog envEmpty fn == RTUnit then
    True
  else match omLookup fn cafs
    Some body => mainBodyIsUnit prog (omDelete fn cafs) body
    None => False
mainBodyIsUnit prog _ (CDict fn _) = returnStamp prog envEmpty fn == RTUnit
mainBodyIsUnit prog cafs (CLet _ pat _ b) =
  mainBodyIsUnit prog (shadowCafs (patBinders pat) cafs) b
-- a `main` with no stamp: Unit where every leaf of the match is
mainBodyIsUnit prog cafs (CDecision _ arms _) = allArmsUnit prog cafs arms
mainBodyIsUnit prog cafs (CMatch _ arms) = allArmsUnit prog cafs arms
mainBodyIsUnit prog cafs (CBlock stmts) = blockTailIsUnit prog cafs stmts
mainBodyIsUnit prog cafs (CStatic e) = mainBodyIsUnit prog cafs e
mainBodyIsUnit _ _ (CLit _ | CLam _ _ | CLetGroup _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _) =
  False

-- whether every arm's body is Unit; a match of no arms shows nothing
allArmsUnit : Prog -> OrdMap CExpr -> List CArm -> Bool
allArmsUnit _ _ [] = False
allArmsUnit prog cafs arms = allArmsUnitGo prog cafs arms

allArmsUnitGo : Prog -> OrdMap CExpr -> List CArm -> Bool
allArmsUnitGo prog cafs xs0 = go xs0
  where
    go [] = True
    go ((CArm pat _ body) :: rest) =
      if mainBodyIsUnit prog (shadowCafs (patBinders pat) cafs) body then
        go rest
      else
        False
    go ((CArmAlt _ _ _) :: rest) = go rest

blockTailIsUnit : Prog -> OrdMap CExpr -> List CStmt -> Bool
blockTailIsUnit _ _ [] = False
blockTailIsUnit prog cafs [CSExpr e] = mainBodyIsUnit prog cafs e
blockTailIsUnit prog cafs ((CSLet _ pat _) :: rest) =
  blockTailIsUnit prog (shadowCafs (patBinders pat) cafs) rest
blockTailIsUnit prog cafs (_ :: rest) = blockTailIsUnit prog cafs rest

-- The top-level nullary value bindings, name -> body (`isValBind`: never `main`).
export
cafBodies : List CBind -> OrdMap CExpr
cafBodies groups = omFromPairs (cafBodyRows groups) omEmpty

cafBodyRows : List CBind -> List (String, CExpr)
cafBodyRows [] = []
cafBodyRows ((CBind name [CClause [] body] _ _) :: rest) =
  if name == "main" then cafBodyRows rest else (name, body) :: cafBodyRows rest
cafBodyRows (_ :: rest) = cafBodyRows rest

-- A local binder of the same name hides a top-level CAF below it.
shadowCafs : List String -> OrdMap CExpr -> OrdMap CExpr
shadowCafs [] cafs = cafs
shadowCafs (x :: xs) cafs = shadowCafs xs (omDelete x cafs)

-- The stamp of `main` itself: the type of the value it holds.
export
mainStamp : Prog -> RuntimeType
mainStamp prog = varStamp prog envEmpty "main"

-- What `main`'s result prints as: its own stamp where that is a printable
-- scalar, else the stamp the body states for itself.
export
mainPrintStamp : Prog -> CExpr -> RuntimeType
mainPrintStamp prog body =
  let own = mainStamp prog
  if isPrintableScalarStamp own then own else cexprStamp prog envEmpty body

isPrintableScalarStamp : RuntimeType -> Bool
isPrintableScalarStamp RTInt = True
isPrintableScalarStamp RTFloat = True
isPrintableScalarStamp RTBool = True
isPrintableScalarStamp RTChar = True
isPrintableScalarStamp RTString = True
isPrintableScalarStamp _ = False

-- the auto-print kind of a main whose result has stamp [t]; a stamp that names no
-- printable scalar prints as an Int
export
stampPrintKind : RuntimeType -> WTy
stampPrintKind RTFloat = WFloat
stampPrintKind RTBool = WBool
stampPrintKind RTString = WStr
stampPrintKind RTChar = WChar
stampPrintKind RTUnit = WUnit
stampPrintKind _ = WInt

-- the externs whose result is Unit
isUnitExtern : String -> Bool
-- Intentional cross-file duplicate of the same helper in llvm_emit.mdk; not consolidating (tiny helper / divergent-by-design backend pair).
-- lint-disable-next-line rule-duplicate-body
isUnitExtern name =
  contains name ["putStr", "putStrLn", "ePutStr", "ePutStrLn", "flushStdout"]

export
refPrintFor : Prog -> WTy -> List String
refPrintFor prog WInt =
  ["    " ++ unboxIntW prog, "    " ++ rtCallW prog "mdk_print_int" 1]
refPrintFor prog WBool = [
  "    ref.cast (ref i31)",
  "    i31.get_u",
  "    " ++ rtCallW prog "mdk_print_bool" 1,
]
refPrintFor prog WStr =
  ["    ref.cast (ref $str)", "    " ++ rtCallW prog "mdk_print_strln" 1]
refPrintFor prog WChar = [
  "    ref.cast (ref i31)",
  "    i31.get_u",
  "    " ++ rtCallW prog "mdk_char_to_str" 1,
  "    " ++ rtCallW prog "mdk_print_strln" 1,
]
refPrintFor prog WFloat = [
  "    ref.cast (ref $float)",
  "    struct.get $float 0",
  "    " ++ rtCallW prog "mdk_float_to_str" 1,
  "    " ++ rtCallW prog "mdk_print_strln" 1,
]
refPrintFor prog WUnit = gapLP prog "ref-mode: Unit main has no value to print"
refPrintFor prog WRef =
  gapLP
    prog
    "ref-mode main produced a non-scalar value — printing ADTs is W6b (Debug)"
# DESUGAR
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "appHead" false) (mem "envEmpty" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "cexprStamp" false) (mem "returnStamp" false) (mem "varStamp" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "missLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_externs") ((mem "runtimeNameW" false))))
(DData Public "WTy" () ((variant "WInt" (ConPos)) (variant "WBool" (ConPos)) (variant "WUnit" (ConPos)) (variant "WStr" (ConPos)) (variant "WRef" (ConPos)) (variant "WChar" (ConPos)) (variant "WFloat" (ConPos))) ())
(DTypeSig true "printFor" (TyFun (TyCon "Prog") (TyFun (TyCon "WTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WInt")) (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_int"))) (ELit (LInt 1))))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WBool")) (EListLit (ELit (LString "    i32.wrap_i64")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_bool"))) (ELit (LInt 1))))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WUnit")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: Unit main has no scalar value to print"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WStr")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a String — internal mode mismatch (strings force ref-mode)"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WChar")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a Char — internal mode mismatch (Char main forces ref-mode)"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WRef")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a (ref eq) — internal mode mismatch"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WFloat")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a Float — internal mode mismatch (Float forces ref-mode)"))))
(DTypeSig true "rawPrintKindW" (TyFun (TyCon "WasmRepr") (TyCon "WTy")))
(DFunDef false "rawPrintKindW" ((PCon "WBool64")) (EVar "WBool"))
(DFunDef false "rawPrintKindW" ((PCon "WUnit64")) (EVar "WUnit"))
(DFunDef false "rawPrintKindW" (PWild) (EVar "WInt"))
(DTypeSig true "mainBodyIsUnit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") PWild (PCon "CApp" (PVar "f") PWild PWild)) (EMatch (EApp (EVar "appHead") (EVar "f")) (arm (PCon "CVar" (PVar "fn") PWild) () (EBinOp "||" (EApp (EVar "isUnitExtern") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "fn"))) (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit")))) (arm (PCon "CDict" (PVar "fn") PWild) () (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit"))) (arm PWild () (EVar "False"))))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CVar" (PVar "fn") PWild)) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit")) (EVar "True") (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "cafs")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EApp (EVar "omDelete") (EVar "fn")) (EVar "cafs"))) (EVar "body"))) (arm (PCon "None") () (EVar "False")))))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") PWild (PCon "CDict" (PVar "fn") PWild)) (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CLet" PWild (PVar "pat") PWild (PVar "b"))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EApp (EVar "shadowCafs") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "cafs"))) (EVar "b")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "allArmsUnit") (EVar "prog")) (EVar "cafs")) (EVar "arms")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "allArmsUnit") (EVar "prog")) (EVar "cafs")) (EVar "arms")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockTailIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "stmts")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "e")))
(DFunDef false "mainBodyIsUnit" (PWild PWild (POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild))) (EVar "False"))
(DTypeSig false "allArmsUnit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "allArmsUnit" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "allArmsUnit" ((PVar "prog") (PVar "cafs") (PVar "arms")) (EApp (EApp (EApp (EVar "allArmsUnitGo") (EVar "prog")) (EVar "cafs")) (EVar "arms")))
(DTypeSig false "allArmsUnitGo" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "allArmsUnitGo" ((PVar "prog") (PVar "cafs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) (PVar "rest"))) (EIf (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EApp (EVar "shadowCafs") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "cafs"))) (EVar "body")) (EApp (EVar "go") (EVar "rest")) (EVar "False"))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "blockTailIsUnit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool")))))
(DFunDef false "blockTailIsUnit" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "blockTailIsUnit" ((PVar "prog") (PVar "cafs") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "e")))
(DFunDef false "blockTailIsUnit" ((PVar "prog") (PVar "cafs") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTailIsUnit") (EVar "prog")) (EApp (EApp (EVar "shadowCafs") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "cafs"))) (EVar "rest")))
(DFunDef false "blockTailIsUnit" ((PVar "prog") (PVar "cafs") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTailIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "rest")))
(DTypeSig true "cafBodies" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "CExpr"))))
(DFunDef false "cafBodies" ((PVar "groups")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "cafBodyRows") (EVar "groups"))) (EVar "omEmpty")))
(DTypeSig false "cafBodyRows" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "cafBodyRows" ((PList)) (EListLit))
(DFunDef false "cafBodyRows" ((PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "cafBodyRows") (EVar "rest")) (EBinOp "::" (ETuple (EVar "name") (EVar "body")) (EApp (EVar "cafBodyRows") (EVar "rest")))))
(DFunDef false "cafBodyRows" ((PCons PWild (PVar "rest"))) (EApp (EVar "cafBodyRows") (EVar "rest")))
(DTypeSig false "shadowCafs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyApp (TyCon "OrdMap") (TyCon "CExpr")))))
(DFunDef false "shadowCafs" ((PList) (PVar "cafs")) (EVar "cafs"))
(DFunDef false "shadowCafs" ((PCons (PVar "x") (PVar "xs")) (PVar "cafs")) (EApp (EApp (EVar "shadowCafs") (EVar "xs")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "cafs"))))
(DTypeSig true "mainStamp" (TyFun (TyCon "Prog") (TyCon "RuntimeType")))
(DFunDef false "mainStamp" ((PVar "prog")) (EApp (EApp (EApp (EVar "varStamp") (EVar "prog")) (EVar "envEmpty")) (ELit (LString "main"))))
(DTypeSig true "mainPrintStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyCon "RuntimeType"))))
(DFunDef false "mainPrintStamp" ((PVar "prog") (PVar "body")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "mainStamp") (EVar "prog"))) (DoExpr (EIf (EApp (EVar "isPrintableScalarStamp") (EVar "own")) (EVar "own") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "body"))))))
(DTypeSig false "isPrintableScalarStamp" (TyFun (TyCon "RuntimeType") (TyCon "Bool")))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTInt")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTFloat")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTBool")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTChar")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTString")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" (PWild) (EVar "False"))
(DTypeSig true "stampPrintKind" (TyFun (TyCon "RuntimeType") (TyCon "WTy")))
(DFunDef false "stampPrintKind" ((PCon "RTFloat")) (EVar "WFloat"))
(DFunDef false "stampPrintKind" ((PCon "RTBool")) (EVar "WBool"))
(DFunDef false "stampPrintKind" ((PCon "RTString")) (EVar "WStr"))
(DFunDef false "stampPrintKind" ((PCon "RTChar")) (EVar "WChar"))
(DFunDef false "stampPrintKind" ((PCon "RTUnit")) (EVar "WUnit"))
(DFunDef false "stampPrintKind" (PWild) (EVar "WInt"))
(DTypeSig false "isUnitExtern" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUnitExtern" ((PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EListLit (ELit (LString "putStr")) (ELit (LString "putStrLn")) (ELit (LString "ePutStr")) (ELit (LString "ePutStrLn")) (ELit (LString "flushStdout")))))
(DTypeSig true "refPrintFor" (TyFun (TyCon "Prog") (TyFun (TyCon "WTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WInt")) (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "unboxIntW") (EVar "prog"))) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_int"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WBool")) (EListLit (ELit (LString "    ref.cast (ref i31)")) (ELit (LString "    i31.get_u")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_bool"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WStr")) (EListLit (ELit (LString "    ref.cast (ref $str)")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_strln"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WChar")) (EListLit (ELit (LString "    ref.cast (ref i31)")) (ELit (LString "    i31.get_u")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_char_to_str"))) (ELit (LInt 1)))) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_strln"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WFloat")) (EListLit (ELit (LString "    ref.cast (ref $float)")) (ELit (LString "    struct.get $float 0")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float_to_str"))) (ELit (LInt 1)))) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_strln"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WUnit")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode: Unit main has no value to print"))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WRef")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode main produced a non-scalar value — printing ADTs is W6b (Debug)"))))
# MARK
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "appHead" false) (mem "envEmpty" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "cexprStamp" false) (mem "returnStamp" false) (mem "varStamp" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "missLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_externs") ((mem "runtimeNameW" false))))
(DData Public "WTy" () ((variant "WInt" (ConPos)) (variant "WBool" (ConPos)) (variant "WUnit" (ConPos)) (variant "WStr" (ConPos)) (variant "WRef" (ConPos)) (variant "WChar" (ConPos)) (variant "WFloat" (ConPos))) ())
(DTypeSig true "printFor" (TyFun (TyCon "Prog") (TyFun (TyCon "WTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WInt")) (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_int"))) (ELit (LInt 1))))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WBool")) (EListLit (ELit (LString "    i32.wrap_i64")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_bool"))) (ELit (LInt 1))))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WUnit")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: Unit main has no scalar value to print"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WStr")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a String — internal mode mismatch (strings force ref-mode)"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WChar")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a Char — internal mode mismatch (Char main forces ref-mode)"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WRef")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a (ref eq) — internal mode mismatch"))))
(DFunDef false "printFor" ((PVar "prog") (PCon "WFloat")) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "scalar-mode main produced a Float — internal mode mismatch (Float forces ref-mode)"))))
(DTypeSig true "rawPrintKindW" (TyFun (TyCon "WasmRepr") (TyCon "WTy")))
(DFunDef false "rawPrintKindW" ((PCon "WBool64")) (EVar "WBool"))
(DFunDef false "rawPrintKindW" ((PCon "WUnit64")) (EVar "WUnit"))
(DFunDef false "rawPrintKindW" (PWild) (EVar "WInt"))
(DTypeSig true "mainBodyIsUnit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") PWild (PCon "CApp" (PVar "f") PWild PWild)) (EMatch (EApp (EVar "appHead") (EVar "f")) (arm (PCon "CVar" (PVar "fn") PWild) () (EBinOp "||" (EApp (EVar "isUnitExtern") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "fn"))) (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit")))) (arm (PCon "CDict" (PVar "fn") PWild) () (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit"))) (arm PWild () (EVar "False"))))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CVar" (PVar "fn") PWild)) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit")) (EVar "True") (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "cafs")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EApp (EVar "omDelete") (EVar "fn")) (EVar "cafs"))) (EVar "body"))) (arm (PCon "None") () (EVar "False")))))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") PWild (PCon "CDict" (PVar "fn") PWild)) (EBinOp "==" (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "fn")) (EVar "RTUnit")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CLet" PWild (PVar "pat") PWild (PVar "b"))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EApp (EVar "shadowCafs") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "cafs"))) (EVar "b")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "allArmsUnit") (EVar "prog")) (EVar "cafs")) (EVar "arms")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "allArmsUnit") (EVar "prog")) (EVar "cafs")) (EVar "arms")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockTailIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "stmts")))
(DFunDef false "mainBodyIsUnit" ((PVar "prog") (PVar "cafs") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "e")))
(DFunDef false "mainBodyIsUnit" (PWild PWild (POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild))) (EVar "False"))
(DTypeSig false "allArmsUnit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "allArmsUnit" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "allArmsUnit" ((PVar "prog") (PVar "cafs") (PVar "arms")) (EApp (EApp (EApp (EVar "allArmsUnitGo") (EVar "prog")) (EVar "cafs")) (EVar "arms")))
(DTypeSig false "allArmsUnitGo" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "allArmsUnitGo" ((PVar "prog") (PVar "cafs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) (PVar "rest"))) (EIf (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EApp (EVar "shadowCafs") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "cafs"))) (EVar "body")) (EApp (EVar "go") (EVar "rest")) (EVar "False"))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "blockTailIsUnit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool")))))
(DFunDef false "blockTailIsUnit" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "blockTailIsUnit" ((PVar "prog") (PVar "cafs") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "e")))
(DFunDef false "blockTailIsUnit" ((PVar "prog") (PVar "cafs") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTailIsUnit") (EVar "prog")) (EApp (EApp (EVar "shadowCafs") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "cafs"))) (EVar "rest")))
(DFunDef false "blockTailIsUnit" ((PVar "prog") (PVar "cafs") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "blockTailIsUnit") (EVar "prog")) (EVar "cafs")) (EVar "rest")))
(DTypeSig true "cafBodies" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "CExpr"))))
(DFunDef false "cafBodies" ((PVar "groups")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "cafBodyRows") (EVar "groups"))) (EVar "omEmpty")))
(DTypeSig false "cafBodyRows" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "cafBodyRows" ((PList)) (EListLit))
(DFunDef false "cafBodyRows" ((PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "cafBodyRows") (EVar "rest")) (EBinOp "::" (ETuple (EVar "name") (EVar "body")) (EApp (EVar "cafBodyRows") (EVar "rest")))))
(DFunDef false "cafBodyRows" ((PCons PWild (PVar "rest"))) (EApp (EVar "cafBodyRows") (EVar "rest")))
(DTypeSig false "shadowCafs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyApp (TyCon "OrdMap") (TyCon "CExpr")))))
(DFunDef false "shadowCafs" ((PList) (PVar "cafs")) (EVar "cafs"))
(DFunDef false "shadowCafs" ((PCons (PVar "x") (PVar "xs")) (PVar "cafs")) (EApp (EApp (EVar "shadowCafs") (EVar "xs")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "cafs"))))
(DTypeSig true "mainStamp" (TyFun (TyCon "Prog") (TyCon "RuntimeType")))
(DFunDef false "mainStamp" ((PVar "prog")) (EApp (EApp (EApp (EVar "varStamp") (EVar "prog")) (EVar "envEmpty")) (ELit (LString "main"))))
(DTypeSig true "mainPrintStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyCon "RuntimeType"))))
(DFunDef false "mainPrintStamp" ((PVar "prog") (PVar "body")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "mainStamp") (EVar "prog"))) (DoExpr (EIf (EApp (EVar "isPrintableScalarStamp") (EVar "own")) (EVar "own") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "envEmpty")) (EVar "body"))))))
(DTypeSig false "isPrintableScalarStamp" (TyFun (TyCon "RuntimeType") (TyCon "Bool")))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTInt")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTFloat")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTBool")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTChar")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" ((PCon "RTString")) (EVar "True"))
(DFunDef false "isPrintableScalarStamp" (PWild) (EVar "False"))
(DTypeSig true "stampPrintKind" (TyFun (TyCon "RuntimeType") (TyCon "WTy")))
(DFunDef false "stampPrintKind" ((PCon "RTFloat")) (EVar "WFloat"))
(DFunDef false "stampPrintKind" ((PCon "RTBool")) (EVar "WBool"))
(DFunDef false "stampPrintKind" ((PCon "RTString")) (EVar "WStr"))
(DFunDef false "stampPrintKind" ((PCon "RTChar")) (EVar "WChar"))
(DFunDef false "stampPrintKind" ((PCon "RTUnit")) (EVar "WUnit"))
(DFunDef false "stampPrintKind" (PWild) (EVar "WInt"))
(DTypeSig false "isUnitExtern" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUnitExtern" ((PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EListLit (ELit (LString "putStr")) (ELit (LString "putStrLn")) (ELit (LString "ePutStr")) (ELit (LString "ePutStrLn")) (ELit (LString "flushStdout")))))
(DTypeSig true "refPrintFor" (TyFun (TyCon "Prog") (TyFun (TyCon "WTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WInt")) (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "unboxIntW") (EVar "prog"))) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_int"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WBool")) (EListLit (ELit (LString "    ref.cast (ref i31)")) (ELit (LString "    i31.get_u")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_bool"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WStr")) (EListLit (ELit (LString "    ref.cast (ref $str)")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_strln"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WChar")) (EListLit (ELit (LString "    ref.cast (ref i31)")) (ELit (LString "    i31.get_u")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_char_to_str"))) (ELit (LInt 1)))) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_strln"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WFloat")) (EListLit (ELit (LString "    ref.cast (ref $float)")) (ELit (LString "    struct.get $float 0")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float_to_str"))) (ELit (LInt 1)))) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_print_strln"))) (ELit (LInt 1))))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WUnit")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode: Unit main has no value to print"))))
(DFunDef false "refPrintFor" ((PVar "prog") (PCon "WRef")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode main produced a non-scalar value — printing ADTs is W6b (Debug)"))))
